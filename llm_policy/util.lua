-- llm_policy.util — small pure helpers shared across the package.
local U = {}

function U.clamp(x, lo, hi)
    if x < lo then return lo end
    if x > hi then return hi end
    return x
end

function U.shallow_copy(t)
    local c = {}
    for k, v in pairs(t) do c[k] = v end
    return c
end

function U.deep_copy(t)
    if type(t) ~= "table" then return t end
    local c = {}
    for k, v in pairs(t) do c[k] = U.deep_copy(v) end
    return c
end

function U.table_keys(t)
    local ks = {}
    for k, _ in pairs(t) do ks[#ks + 1] = k end
    return ks
end

function U.table_contains(t, v)
    for _, x in ipairs(t) do
        if x == v then return true end
    end
    return false
end

-- Composite key for per-(provider,model) runtime state (EMA, etc.).
function U.pm_key(provider_id, model_family)
    return provider_id .. "|" .. model_family
end

-- Breaker key of the marketplace seller a candidate is pinned to, or nil.
function U.seller_breaker_key(cand)
    local peer = cand.offer and cand.offer.peer_id
    if peer == nil then return nil end
    return cand.provider_id .. "@" .. tostring(peer)
end

-- A candidate is breaker-open when its provider's or its seller's breaker is.
function U.breaker_open(breakers, cand)
    if not breakers then return false end
    if breakers[cand.provider_id] == true then return true end
    local seller = U.seller_breaker_key(cand)
    return seller ~= nil and breakers[seller] == true
end

-- Deterministic, portable PRNG (MINSTD LCG). Stays < 2^53 so it is identical
-- under any Lua (5.4 ints, mlua, float-only). Warms up so small seeds (1,2,3…)
-- decorrelate. Returns a closure yielding floats in (0,1). Used by seeded
-- selectors (rank) and seeded mutation (mutate) so divergence is reproducible.
function U.lcg(seed)
    local s = (seed or 0) % 2147483647
    if s <= 0 then s = s + 2147483646 end
    local function step()
        s = (s * 16807) % 2147483647
        return s
    end
    for _ = 1, 4 do step() end
    return function() return step() / 2147483647 end
end

return U
