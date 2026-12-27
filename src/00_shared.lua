-- AudioBooks SNR93: аудиокниги с Aknigi24
local BASE = "https://aknigi24.com"
local KNIG_BASE = "https://knigavuhe.org"
local AKNIGAME_BASE = "https://akniga.me"
local POSITIONS_KEY = "audiobooks_positions"
local PREFERENCES_KEY = "audiobooks_preferences"
local SPEAKER_IDS_KEY = "audiobooks_speaker_ids"
local SHARED_SCOPE = {}
local LEGACY_COOKIE_KEY = "aknigi24_cookie"
local TTL_DAYS = 90
local TTL_SEC = TTL_DAYS * 86400
local MAX_SEARCH_RESULTS = 5
local MAX_KNIG_RESULTS = 10
local MAX_AKNIGAME_RESULTS = 10
local dev = false

local current_book = nil
local pending_playback = nil
local audiobook_playlist_queue = nil
local is_paused = false
local watch_timer_id = nil
local advancing = false
local last_save_at = 0
local active_speaker_id = nil
local dialog_speaker_id = nil

local function dev_log(msg)
    if not dev then return end
    if jarvis.log then
        pcall(jarvis.log, "[audiobooks] " .. tostring(msg))
    else
        print("[audiobooks] " .. tostring(msg))
    end
end

local function close_active_dialog()
    if jarvis and jarvis.dialog and type(jarvis.dialog.close) == "function" then
        pcall(jarvis.dialog.close)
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

local function valid_speaker_id(value)
    local id = trim(value)
    -- who.id — непрозрачный идентификатор SDK. Ограничиваем символы, чтобы
    -- его можно было безопасно хранить в ключе и передавать в действия панели.
    if #id == 0 or #id > 64 or not id:match("^[A-Za-z0-9_%-]+$") then return nil end
    return id
end

local function known_speakers()
    local raw = setting(SPEAKER_IDS_KEY)
    local ok, values = pcall(jarvis.json.decode, raw ~= "" and raw or "[]")
    if not ok or type(values) ~= "table" then return {} end
    local by_id = {}
    for _, value in ipairs(values) do
        local id = valid_speaker_id(type(value) == "table" and value.id or value)
        if id then
            by_id[id] = {
                id = id,
                name = type(value) == "table" and trim(value.name) or ""
            }
        end
    end
    local speakers = {}
    for _, item in pairs(by_id) do speakers[#speakers + 1] = item end
    table.sort(speakers, function(a, b)
        local name_a = norm_cmd(a.name)
        local name_b = norm_cmd(b.name)
        if name_a == name_b then return a.id < b.id end
        if name_a == "" then return false end
        if name_b == "" then return true end
        return name_a < name_b
    end)
    return speakers
end

local function speaker_id_by_name(value)
    local name = norm_cmd(trim(value))
    if name == "" then return nil end
    local matched_id = nil
    for _, speaker in ipairs(known_speakers()) do
        if norm_cmd(speaker.name) == name then
            if matched_id and matched_id ~= speaker.id then return nil end
            matched_id = speaker.id
        end
    end
    return matched_id
end

local function set_active_speaker(ctx)
    local speaker = type(ctx) == "table" and ctx.speaker or nil
    -- Ядро передаёт лучшего кандидата и при confident=false. Если кандидата нет, голос не распознан.
    if type(speaker) ~= "table" then
        active_speaker_id = nil
        return nil
    end
    active_speaker_id = type(speaker) == "table" and valid_speaker_id(speaker.id) or nil
    if active_speaker_id then
        local speakers = known_speakers()
        local name = trim(speaker.name)
        local found = false
        for _, item in ipairs(speakers) do
            if item.id == active_speaker_id then
                if name ~= "" then item.name = name end
                found = true
                break
            end
        end
        if not found then speakers[#speakers + 1] = { id = active_speaker_id, name = name } end
        pcall(jarvis.store.set, SPEAKER_IDS_KEY, jarvis.json.encode(speakers))
    end
    return active_speaker_id
end

local function storage_key(base_key, speaker_id)
    local id = valid_speaker_id(speaker_id)
    return id and (base_key .. "_user_" .. id) or base_key
end

local function active_scope()
    return active_speaker_id or SHARED_SCOPE
end

local function book_scope(book)
    if type(book) == "table" and book.speaker_scope_bound then
        return book.speaker_id or SHARED_SCOPE
    end
    return type(book) == "table" and book.speaker_id or active_scope()
end

local function scope_token(scope)
    local id = valid_speaker_id(scope)
    return id or "shared"
end

local function parse_scope_token(value)
    if value == "shared" then return SHARED_SCOPE end
    return valid_speaker_id(value)
end

local function scope_user_id(scope)
    return scope == SHARED_SCOPE and nil or valid_speaker_id(scope)
end

local function scope_label(scope)
    if scope == SHARED_SCOPE then return "Без профиля" end
    local id = valid_speaker_id(scope)
    if not id then return "Неизвестный профиль" end
    for _, speaker in ipairs(known_speakers()) do
        if speaker.id == id then
            local name = trim(speaker.name)
            if name ~= "" then return name end
            break
        end
    end
    return "Профиль …" .. id:sub(-6)
end

local function position_key_for(provider, book_id)
    if provider == "knigavuhe" or provider == "aknigame" then
        return provider .. ":" .. tostring(book_id)
    end
    return tostring(book_id)
end

local function load_positions(speaker_id)
    local raw = setting(storage_key(POSITIONS_KEY, speaker_id == nil and active_scope() or speaker_id))
    if raw == "" then return {} end
    local ok, data = pcall(jarvis.json.decode, raw)
    if ok and type(data) == "table" then return data end
    return {}
end

local function save_positions(map, speaker_id)
    pcall(jarvis.store.set, storage_key(POSITIONS_KEY, speaker_id == nil and active_scope() or speaker_id), jarvis.json.encode(map))
end

local function load_preferences(speaker_id)
    local raw = setting(storage_key(PREFERENCES_KEY, speaker_id == nil and active_scope() or speaker_id))
    if raw == "" then return {} end
    local ok, data = pcall(jarvis.json.decode, raw)
    if ok and type(data) == "table" then return data end
    return {}
end

local function save_preferences(map, speaker_id)
    pcall(jarvis.store.set, storage_key(PREFERENCES_KEY, speaker_id == nil and active_scope() or speaker_id), jarvis.json.encode(map))
end

local function merge_recent_records(target, source)
    local count = 0
    for key, record in pairs(source) do
        if type(record) == "table" then
            local existing = target[key]
            if type(existing) ~= "table" or (tonumber(record.updated) or 0) > (tonumber(existing.updated) or 0) then
                target[key] = record
            end
            count = count + 1
        end
    end
    return count
end

local function store_json_map(key, map)
    local ok, err = pcall(function()
        jarvis.store.set(key, jarvis.json.encode(map))
    end)
    if not ok then return nil, tostring(err) end
    return true
end

local function move_shared_history_to(speaker_id)
    speaker_id = valid_speaker_id(speaker_id)
    if not speaker_id then return nil, "Не удалось определить целевой профиль." end

    local source_positions = load_positions(SHARED_SCOPE)
    local source_preferences = load_preferences(SHARED_SCOPE)
    if next(source_positions) == nil and next(source_preferences) == nil then
        return nil, "Общая история книг уже пуста."
    end

    local target_positions = load_positions(speaker_id)
    local target_preferences = load_preferences(speaker_id)
    local moved_books = merge_recent_records(target_positions, source_positions)
    local moved_preferences = merge_recent_records(target_preferences, source_preferences)

    local saved, err = store_json_map(storage_key(POSITIONS_KEY, speaker_id), target_positions)
    if not saved then return nil, "Не удалось сохранить книги в профиль: " .. tostring(err) end
    saved, err = store_json_map(storage_key(PREFERENCES_KEY, speaker_id), target_preferences)
    if not saved then return nil, "Книги скопированы, но не удалось сохранить выбор озвучки: " .. tostring(err) end

    local cleared
    cleared, err = store_json_map(POSITIONS_KEY, {})
    if not cleared then return nil, "История сохранена в профиле, но общую историю не удалось очистить: " .. tostring(err) end
    cleared, err = store_json_map(PREFERENCES_KEY, {})
    if not cleared then return nil, "Книги перенесены, но общие предпочтения озвучки не удалось очистить: " .. tostring(err) end

    return {
        books = moved_books,
        preferences = moved_preferences
    }
end

local function book_position_key(book)
    local book_id = type(book) == "table" and book.bookId or book
    if type(book) == "table" and (book.provider == "knigavuhe" or book.provider == "aknigame") then
        return book.provider .. ":" .. tostring(book_id)
    end
    return tostring(book_id)
end

local function prune_positions(speaker_id)
    if speaker_id == nil then speaker_id = active_scope() end
    local map = load_positions(speaker_id)
    local now = math.floor(jarvis.now() / 1000)
    local changed = false
    for id, rec in pairs(map) do
        if type(rec) == "table" and (now - (tonumber(rec.updated) or 0)) > TTL_SEC then
            map[id] = nil
            changed = true
        end
    end
    if changed then save_positions(map, speaker_id) end
    return map
end

local function set_position(book, chapter, pos)
    if type(book) ~= "table" or not book.bookId then return end
    local speaker_id = book_scope(book)
    local map = prune_positions(speaker_id)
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
    save_positions(map, speaker_id)
end

local function mark_chapter_completed(book, chapter)
    if type(book) ~= "table" or not book.bookId then return end
    local speaker_id = book_scope(book)
    local map = prune_positions(speaker_id)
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
    save_positions(map, speaker_id)
end
local function clear_position(book)
    local speaker_id = type(book) == "table" and book_scope(book) or active_scope()
    local map = prune_positions(speaker_id)
    map[book_position_key(book)] = nil
    save_positions(map, speaker_id)
end

local function preference_key(book)
    if book.provider == "aknigame" then
        return "aknigame|" .. norm_cmd(book.title) .. "|"
    end
    return tostring(book.provider or "knigavuhe") .. "|" .. norm_cmd(book.title) .. "|" .. norm_cmd(book.author)
end

local function remember_preference(book)
    if type(book) ~= "table" or (book.provider ~= "knigavuhe" and book.provider ~= "aknigame") then return end
    local speaker_id = book_scope(book)
    local prefs = load_preferences(speaker_id)
    prefs[preference_key(book)] = {
        bookId = tostring(book.bookId),
        slug = tostring(book.slug or ""),
        title = tostring(book.title or ""),
        author = tostring(book.author or ""),
        reader = tostring(book.reader or ""),
        updated = math.floor(jarvis.now() / 1000)
    }
    save_preferences(prefs, speaker_id)
end

local function forget_preference(book)
    if type(book) ~= "table" or (book.provider ~= "knigavuhe" and book.provider ~= "aknigame") then return end
    local speaker_id = book_scope(book)
    local prefs = load_preferences(speaker_id)
    local prefix = tostring(book.provider) .. "|"
    local book_id = tostring(book.bookId or "")
    for key, record in pairs(prefs) do
        if tostring(key):sub(1, #prefix) == prefix and type(record) == "table"
            and tostring(record.bookId or "") == book_id then
            prefs[key] = nil
        end
    end
    save_preferences(prefs, speaker_id)
end
