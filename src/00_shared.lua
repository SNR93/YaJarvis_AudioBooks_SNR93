-- AudioBooks SNR93: аудиокниги с Aknigi24
local BASE = "https://aknigi24.com"
local KNIG_BASE = "https://knigavuhe.org"
local AKNIGAME_BASE = "https://akniga.me"
local POSITIONS_KEY = "audiobooks_positions"
local PREFERENCES_KEY = "audiobooks_preferences"
local LEGACY_COOKIE_KEY = "aknigi24_cookie"
local TTL_DAYS = 90
local TTL_SEC = TTL_DAYS * 86400
local MAX_SEARCH_RESULTS = 5
local MAX_KNIG_RESULTS = 10
local MAX_AKNIGAME_RESULTS = 10
local dev = false

local current_book = nil
local is_paused = false
local watch_timer_id = nil
local advancing = false
local last_save_at = 0

local function dev_log(msg)
    if not dev then return end
    if jarvis.log then
        pcall(jarvis.log, "[audiobooks] " .. tostring(msg))
    else
        print("[audiobooks] " .. tostring(msg))
    end
end

local function trim(s)
    return tostring(s or ""):gsub("^%s*(.-)%s*$", "%1")
end

local function norm_cmd(text)
    local raw = trim(text)
    if jarvis.norm then
        local ok, res = pcall(jarvis.norm, raw)
        if ok and type(res) == "string" then return trim(res):lower() end
    end
    return raw:lower()
end

local function strip_wake_prefix(q)
    return q:gsub("^алиса[,%s]+", ""):gsub("^джарвис[,%s]+", ""):gsub("^яндекс[,%s]+", "")
end

local function normalize_text(text)
    return strip_wake_prefix(norm_cmd(text))
end

local function setting(key)
    local v = jarvis.store.get(key)
    return type(v) == "string" and v or ""
end

local SOURCE_SETTING_KEYS = {
    aknigi24 = "source_aknigi24_enabled",
    knigavuhe = "source_knigavuhe_enabled",
    aknigame = "source_aknigame_enabled"
}

local function source_enabled(provider)
    local key = SOURCE_SETTING_KEYS[tostring(provider or "")]
    if not key then return false end
    local settings = type(jarvis.settings) == "table" and jarvis.settings or {}
    return settings[key] ~= false
end

local function source_label(provider)
    if provider == "knigavuhe" then return "Knigavuhe" end
    if provider == "aknigame" then return "Akniga.me" end
    if provider == "aknigi24" then return "Aknigi24" end
    return "источник"
end

local function empty_array()
    return jarvis.json.decode("[]")
end

-- ===== Позиции =====

local function load_positions()
    local raw = setting(POSITIONS_KEY)
    if raw == "" then return {} end
    local ok, data = pcall(jarvis.json.decode, raw)
    if ok and type(data) == "table" then return data end
    return {}
end

local function save_positions(map)
    pcall(jarvis.store.set, POSITIONS_KEY, jarvis.json.encode(map))
end

local function load_preferences()
    local raw = setting(PREFERENCES_KEY)
    if raw == "" then return {} end
    local ok, data = pcall(jarvis.json.decode, raw)
    if ok and type(data) == "table" then return data end
    return {}
end

local function save_preferences(map)
    pcall(jarvis.store.set, PREFERENCES_KEY, jarvis.json.encode(map))
end

local function book_position_key(book)
    local book_id = type(book) == "table" and book.bookId or book
    if type(book) == "table" and (book.provider == "knigavuhe" or book.provider == "aknigame") then
        return book.provider .. ":" .. tostring(book_id)
    end
    return tostring(book_id)
end

local function prune_positions()
    local map = load_positions()
    local now = math.floor(jarvis.now() / 1000)
    local changed = false
    for id, rec in pairs(map) do
        if type(rec) == "table" and (now - (tonumber(rec.updated) or 0)) > TTL_SEC then
            map[id] = nil
            changed = true
        end
    end
    if changed then save_positions(map) end
    return map
end

local function set_position(book, chapter, pos)
    if type(book) ~= "table" or not book.bookId then return end
    local map = prune_positions()
    local key = book_position_key(book)
    local previous = type(map[key]) == "table" and map[key] or {}
    local completed = type(previous.completedChapters) == "table" and previous.completedChapters or nil
    if completed == nil then
        completed = {}
        local previous_chapter = tonumber(previous.chapter)
        if previous_chapter then
            for _, item in ipairs(book.chapters or {}) do
                local chapter_id = type(item) == "table" and tonumber(item.n) or nil
                if chapter_id and chapter_id < previous_chapter then completed[#completed + 1] = chapter_id end
            end
        end
    end
    map[key] = {
        provider = book.provider or "aknigi24",
        title = book.title or "",
        author = book.author or "",
        reader = book.reader or "",
        bookId = tostring(book.bookId),
        slug = book.slug or "",
        url = book.url or "",
        cover = book.cover or previous.cover or "",
        chapterCount = type(book.chapters) == "table" and #book.chapters or tonumber(previous.chapterCount) or 0,
        completedChapters = completed,
        chapter = tonumber(chapter) or 1,
        pos = math.max(0, math.floor(tonumber(pos) or 0)),
        updated = math.floor(jarvis.now() / 1000)
    }
    save_positions(map)
end

local function mark_chapter_completed(book, chapter)
    if type(book) ~= "table" or not book.bookId then return end
    local map = prune_positions()
    local key = book_position_key(book)
    local record = type(map[key]) == "table" and map[key] or {}
    local completed = type(record.completedChapters) == "table" and record.completedChapters or {}
    local chapter_id = tonumber(chapter)
    if not chapter_id then return end
    for _, existing in ipairs(completed) do
        if tonumber(existing) == chapter_id then return end
    end
    completed[#completed + 1] = chapter_id
    table.sort(completed)
    record.provider = book.provider or "aknigi24"
    record.title = book.title or record.title or ""
    record.author = book.author or record.author or ""
    record.reader = book.reader or record.reader or ""
    record.bookId = tostring(book.bookId)
    record.slug = book.slug or record.slug or ""
    record.url = book.url or record.url or ""
    record.cover = book.cover or record.cover or ""
    record.chapterCount = type(book.chapters) == "table" and #book.chapters or tonumber(record.chapterCount) or 0
    record.completedChapters = completed
    record.chapter = chapter_id
    record.pos = 0
    record.updated = math.floor(jarvis.now() / 1000)
    map[key] = record
    save_positions(map)
end
local function clear_position(book)
    local map = prune_positions()
    map[book_position_key(book)] = nil
    save_positions(map)
end

local function preference_key(book)
    if book.provider == "aknigame" then
        return "aknigame|" .. norm_cmd(book.title) .. "|"
    end
    return tostring(book.provider or "knigavuhe") .. "|" .. norm_cmd(book.title) .. "|" .. norm_cmd(book.author)
end

local function remember_preference(book)
    if type(book) ~= "table" or (book.provider ~= "knigavuhe" and book.provider ~= "aknigame") then return end
    local prefs = load_preferences()
    prefs[preference_key(book)] = {
        bookId = tostring(book.bookId),
        slug = tostring(book.slug or ""),
        title = tostring(book.title or ""),
        author = tostring(book.author or ""),
        reader = tostring(book.reader or ""),
        updated = math.floor(jarvis.now() / 1000)
    }
    save_preferences(prefs)
end
