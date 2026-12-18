-- Marketplace sellers have their own circuit breakers beside their provider's:
-- one failing seller must not hide the provider's other sellers, while a
-- failure that never reached a seller is evidence against the provider.

local t = require("_assert")
local router = dofile("router.lua")
local r = router._test
local fields = require("llm_policy.fields")

local function config()
    return {
        providers = {
            mkt = { discovery = "marketplace", discovery_id = "mkt",
                    api_kind = "openai_compatible", tier = "marketplace" },
            p2  = { discovery = "static", base_url = "http://p2",
                    api_kind = "openai_compatible", auth_env = "P2_KEY", tier = "fallback" },
        },
        models = {
            m1 = { served_by = { { provider = "p2" } },
                   capabilities = { context = 8000 }, static_quality_hint = 0.7 },
        },
        profiles = { default = { retry_policy = "balanced", scorer = { "field", "context" } } },
        retry_policies = {
            balanced = {
                payment_required = { action = "next_candidate", open_breaker_ms = 300000 },
                rate_limit   = { action = "next_candidate", open_breaker_ms = 30000 },
                server_error = { action = "next_candidate" },
                unknown      = { action = "next_candidate" },
            },
        },
    }
end

local function offer(peer, context)
    return { model_family = "m1", seller_endpoint = "http://buyer", peer_id = peer,
             capabilities = { context = context } }
end

local now = 0

-- Responses are consumed in order per seller (peer id) or static provider.
local function mock_host(responses, channel_funded)
    local counts, log = {}, {}
    now = 0
    host = {
        log = function() end, env = function() return nil end, sleep_ms = function() end,
        now_ms = function() now = now + 50; return now end,
        discover = function()
            local first = offer("s1", 40000)
            first.channel_funded = channel_funded
            return { ok = true, fetched_at_ms = 0,
                     offers = { first, offer("s2", 30000), offer("s3", 20000) } }
        end,
        call_provider = function(req)
            local who = req.offer and req.offer.peer_id or req.provider_id
            counts[who] = (counts[who] or 0) + 1
            log[#log + 1] = who
            return (responses[who] or {})[counts[who]]
                or { ok = false, error_kind = "unknown", http_status = 0 }
        end,
    }
    return log
end

local function reset()
    r.reset()
    mock_host({})
    assert(router.init(config()))
end

local function breakers() return r.runtime().circuit_breakers end

t.test("a seller's rate_limit opens that seller's breaker, not its provider's", function()
    reset()
    local log = mock_host({
        s1 = { { ok = false, error_kind = "rate_limit", http_status = 429 } },
        s2 = { { ok = true, response = { text = "s2" } }, { ok = true, response = { text = "s2" } } },
    })
    router.execute({ prompt = "hi", profile = "default" })
    t.truthy(breakers()["mkt@s1"].open, "seller breaker open")
    t.eq(breakers()["mkt@s1"].provider_id, "mkt", "seller breaker names its provider")
    t.eq(breakers()["mkt@s1"].peer_id, "s1", "seller breaker names its seller")
    t.falsy(breakers().mkt and breakers().mkt.open, "provider breaker stays closed")

    local res = router.execute({ prompt = "hi", profile = "default" })
    t.eq(log[3], "s2", "the next request goes to another seller first")
    t.eq(res.response.text, "s2")
end)

t.test("failures spread over sellers do not open the provider", function()
    reset()
    mock_host({
        s1 = { { ok = false, error_kind = "server_error", http_status = 500 } },
        s2 = { { ok = false, error_kind = "server_error", http_status = 500 } },
        s3 = { { ok = false, error_kind = "server_error", http_status = 500 } },
        p2 = { { ok = true, response = { text = "p2" } } },
    })
    router.execute({ prompt = "hi", profile = "default" })
    t.falsy(breakers().mkt, "no provider evidence from seller failures")
    for _, peer in ipairs({ "s1", "s2", "s3" }) do
        t.eq(breakers()["mkt@" .. peer].consecutive_failures, 1, peer .. " counted once")
    end
end)

t.test("failures that never reached a seller count against the provider", function()
    reset()
    local unreached = { ok = false, error_kind = "server_error", http_status = 502,
                        seller_unreached = true }
    mock_host({ s1 = { unreached }, s2 = { unreached }, s3 = { unreached },
                p2 = { { ok = true, response = { text = "p2" } } } })
    router.execute({ prompt = "hi", profile = "default" })
    t.truthy(breakers().mkt.open, "provider breaker open after the threshold")
    t.falsy(breakers()["mkt@s1"], "no seller blamed")
    local ranked = router.rank({ prompt = "hi", profile = "default" })
    for _, row in ipairs(ranked) do
        if row.candidate.provider_id == "mkt" then
            t.eq(row.score, 0, "every seller of an open provider is demoted")
        end
    end
end)

t.test("a seller held back locally is busy, not its provider down", function()
    reset()
    mock_host({
        s1 = { { ok = false, error_kind = "rate_limit", seller_unreached = true } },
        s2 = { { ok = true, response = { text = "s2" } } },
    })
    router.execute({ prompt = "hi", profile = "default" })
    t.truthy(breakers()["mkt@s1"].open, "the busy seller is held")
    t.falsy(breakers().mkt, "the provider is not")
end)

t.test("a seller's success clears its own and its provider's breaker", function()
    reset()
    local b = breakers()
    b.mkt = { open = false, consecutive_failures = 2 }
    b["mkt@s1"] = { open = false, consecutive_failures = 2, provider_id = "mkt", peer_id = "s1" }
    b["mkt@s2"] = { open = false, consecutive_failures = 2, provider_id = "mkt", peer_id = "s2" }
    mock_host({ s1 = { { ok = true, response = { text = "s1" } } } })
    router.execute({ prompt = "hi", profile = "default" })
    t.eq(b.mkt.consecutive_failures, 0, "provider cleared")
    t.eq(b["mkt@s1"], nil, "a healthy seller keeps no record")
    t.eq(b["mkt@s2"].consecutive_failures, 2, "other sellers keep their evidence")
end)

t.test("breaker_open reads the seller's and the provider's breaker", function()
    local schema = fields.schema({})
    local get = schema.decls.breaker_open.get
    local seller = { provider_id = "mkt", offer = { peer_id = "s1" } }
    local other = { provider_id = "mkt", offer = { peer_id = "s2" } }
    local ctx = { state = { breakers = { ["mkt@s1"] = true } } }
    t.truthy(get(seller, ctx), "own seller breaker")
    t.falsy(get(other, ctx), "another seller's breaker")
    t.falsy(r.filter.breaker_closed()(seller, ctx), "filter rejects the open seller")
    t.truthy(r.filter.breaker_closed()(other, ctx), "filter keeps the other seller")
    ctx.state.breakers = { mkt = true }
    t.truthy(get(other, ctx), "provider breaker covers every seller")
    t.falsy(r.filter.breaker_closed()(other, ctx), "filter rejects sellers of an open provider")
end)

t.test("provider_status lists seller breakers under their provider", function()
    reset()
    local b = breakers()
    b["mkt@s1"] = { open = true, opened_at_ms = 0, open_until_ms = 30000,
                    consecutive_failures = 1, provider_id = "mkt", peer_id = "s1" }
    local ps = router.provider_status(1000)
    t.falsy(ps.providers["mkt@s1"], "a seller is not a provider")
    t.truthy(ps.providers.mkt.sellers.s1.open, "seller breaker reported")
    t.truthy(ps.providers.mkt.available, "one open seller leaves its provider available")
end)

t.test("dump_state and restore_state carry seller breakers", function()
    reset()
    breakers()["mkt@s1"] = { open = true, opened_at_ms = 0, open_until_ms = 1e12,
                             consecutive_failures = 1, provider_id = "mkt", peer_id = "s1" }
    local snapshot = router.dump_state()
    r.reset()
    assert(router.init(config()))
    router.restore_state(snapshot)
    t.truthy(breakers()["mkt@s1"].open, "restored")
    t.truthy(r.circuit_breaker_state("mkt@s1", 1000), "still open")
end)

t.test("a recovered seller breaker is dropped", function()
    reset()
    breakers()["mkt@s1"] = { open = true, opened_at_ms = 0, open_until_ms = 30000,
                             consecutive_failures = 1, provider_id = "mkt", peer_id = "s1" }
    breakers().mkt = { open = true, opened_at_ms = 0, open_until_ms = 30000, consecutive_failures = 3 }
    t.falsy(r.circuit_breaker_state("mkt@s1", 30000), "recovered at its deadline")
    t.eq(breakers()["mkt@s1"], nil, "and forgotten")
    t.falsy(r.circuit_breaker_state("mkt", 30000), "provider recovered")
    t.truthy(breakers().mkt, "provider records stay")
end)

t.test("payment_required on a funded channel leaves other sellers available", function()
    reset()
    local log = mock_host({
        s1 = { { ok = false, error_kind = "payment_required", http_status = 402 } },
        s2 = { { ok = true, response = { text = "s2" } }, { ok = true, response = { text = "s2" } } },
    }, true)
    router.execute({ prompt = "hi", profile = "default" })
    local b = breakers()["mkt@s1"]
    t.truthy(b and b.open, "the drained seller's breaker opens")
    t.eq(b.open_until_ms - b.opened_at_ms, 300000, "for the action's window")
    t.falsy(breakers().mkt and breakers().mkt.open, "provider stays available")
    router.execute({ prompt = "hi", profile = "default" })
    t.eq(log[3], "s2", "the next request prefers another seller")
end)

for _, case in ipairs({
    { name = "unknown channel" },
    { name = "unfunded channel", funded = false },
    { name = "unreached seller", funded = true, unreached = true },
}) do
    t.test("payment_required stops the whole provider: " .. case.name, function()
        reset()
        mock_host({
            s1 = { { ok = false, error_kind = "payment_required", http_status = 402,
                     seller_unreached = case.unreached } },
            p2 = { { ok = true, response = { text = "p2" } } },
        }, case.funded)
        router.execute({ prompt = "hi", profile = "default" })
        local b = breakers().mkt
        t.truthy(b.open, "provider breaker open")
        t.eq(b.open_until_ms - b.opened_at_ms, 300000, "for the action's window")
        t.falsy(breakers()["mkt@s1"], "no seller breaker")
    end)
end

t.test("seller failures stamp their time and add up within the failure window", function()
    reset()
    mock_host({ s1 = { { ok = false, error_kind = "server_error", http_status = 500 } },
                s2 = { { ok = true, response = { text = "s2" } } } })
    breakers()["mkt@s1"] = { open = false, consecutive_failures = 2, last_failure_ms = 0,
                             provider_id = "mkt", peer_id = "s1" }
    router.execute({ prompt = "hi", profile = "default" })
    local b = breakers()["mkt@s1"]
    t.truthy(b.open, "third failure in the window opens it")
    t.truthy(b.last_failure_ms > 0, "failure time stamped")
end)

t.test("old closed seller entries are forgotten", function()
    reset()
    mock_host({ s1 = { { ok = false, error_kind = "server_error", http_status = 500 } },
                s2 = { { ok = true, response = { text = "s2" } } } })
    now = r.defaults().circuit_breaker_failure_ms + 1000
    breakers()["mkt@s1"] = { open = false, consecutive_failures = 2, last_failure_ms = 0,
                             provider_id = "mkt", peer_id = "s1" }
    breakers()["mkt@s3"] = { open = false, consecutive_failures = 1, last_failure_ms = 0,
                             provider_id = "mkt", peer_id = "s3" }
    breakers().mkt = { open = false, consecutive_failures = 1 }
    router.execute({ prompt = "hi", profile = "default" })
    t.eq(breakers()["mkt@s3"], nil, "an idle old entry is dropped")
    t.eq(breakers()["mkt@s1"].consecutive_failures, 1, "an old streak does not add up")
    t.falsy(breakers()["mkt@s1"].open)
    t.truthy(breakers().mkt, "provider entries are kept")
end)
