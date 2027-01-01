-- ===== HTTP =====

local function fetch_site(base, path, timeout_ms)
    local url = path:match("^https?://") and path or (base .. path)
    local headers = {
        ["Accept"] = "text/html,application/xhtml+xml,application/json",
        ["Accept-Language"] = "ru-RU,ru;q=0.9",
        ["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"
    }
    local ok, resp = pcall(jarvis.fetch, url, {
        method = "GET",
        timeout_ms = tonumber(timeout_ms) or 12000,
        headers = headers
    })
    if not ok or type(resp) ~= "table" then
        return nil, "Ошибка сети"
    end
    if not resp.ok then
        return nil, "HTTP " .. tostring(resp.status)
    end
    return tostring(resp.body or ""), nil
end

local function fetch_page(path, timeout_ms)
    return fetch_site(BASE, path, timeout_ms)
end

local function fetch_knig_page(path, timeout_ms)
    return fetch_site(KNIG_BASE, path, timeout_ms)
end

local function fetch_aknigame_page(path, timeout_ms)
    return fetch_site(AKNIGAME_BASE, path, timeout_ms)
end
