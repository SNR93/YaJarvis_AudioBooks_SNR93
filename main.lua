-- Generated from src modules by build.ps1.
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

-- ===== Парсинг =====

local html_entities = {
    amp = "&", quot = '"', apos = "'", lt = "<", gt = ">", nbsp = " ",
    ndash = "–", mdash = "—", laquo = "«", raquo = "»", hellip = "…",
    lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”", copy = "©"
}

local function utf8_from_codepoint(codepoint)
    if codepoint < 0 or codepoint > 0x10FFFF or (codepoint >= 0xD800 and codepoint <= 0xDFFF) then
        return ""
    end
    if codepoint < 0x80 then return string.char(codepoint) end
    if codepoint < 0x800 then
        return string.char(0xC0 + math.floor(codepoint / 0x40), 0x80 + codepoint % 0x40)
    end
    if codepoint < 0x10000 then
        return string.char(0xE0 + math.floor(codepoint / 0x1000),
            0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
    end
    return string.char(0xF0 + math.floor(codepoint / 0x40000),
        0x80 + math.floor(codepoint / 0x1000) % 0x40,
        0x80 + math.floor(codepoint / 0x40) % 0x40, 0x80 + codepoint % 0x40)
end

local function decode_html_entities(value)
    value = tostring(value or "")
    value = value:gsub("&#[xX]([%da-fA-F]+);", function(hex)
        return utf8_from_codepoint(tonumber(hex, 16) or -1)
    end)
    value = value:gsub("&#(%d+);", function(decimal)
        return utf8_from_codepoint(tonumber(decimal, 10) or -1)
    end)
    return (value:gsub("&([%a]+);", function(name)
        return html_entities[name:lower()] or "&" .. name .. ";"
    end))
end

local function html_to_text(value)
    value = tostring(value or ""):gsub("<[^>]->", " ")
    value = decode_html_entities(value):gsub("%s+", " ")
    return trim(value)
end

local function normalize_cover_url(value, base)
    value = trim(decode_html_entities(value))
    if value == "" then return "" end
    if value:match("^data:image/") then return value end
    if value:match("^https://") then return value end
    if value:match("^http://") then return "https://" .. value:sub(8) end
    if value:match("^//") then return "https:" .. value end
    if value:sub(1, 1) == "/" then return base .. value end
    return base .. "/" .. value
end

local function parse_search_results(html)
    local results = {}
    local seen = {}
    local function add_result(slug, title)
        if slug and not seen[slug] then
            title = html_to_text(title)
            seen[slug] = true
            results[#results + 1] = { slug = slug, title = title ~= "" and title or slug }
        end
    end

    -- Сначала берём ссылку из заголовка карточки: ссылка на обложку идёт раньше
    -- и содержит только рейтинг, число скачиваний и длительность.
    for slug, title in html:gmatch('<h5[^>]*class="[^"]*card%-title[^"]*"[^>]*>%s*<a[^>]-href="[^"]*/book/([%w%-]+)"[^>]*>(.-)</a>') do
        add_result(slug, title)
    end
    if #results > 0 then return results end

    -- Запасной разбор для страниц с другой разметкой; у обложки используем alt.
    for attributes, inner in html:gmatch('<a([^>]*)>(.-)</a>') do
        local href = attributes:match('href%s*=%s*"([^"]+)"') or attributes:match("href%s*=%s*'([^']+)'")
        local slug = href and href:match("/book/([%w%-]+)")
        local title = inner:match('<img[^>]-alt%s*=%s*"([^"]*)"') or inner:match("<img[^>]-alt%s*=%s*'([^']*)'") or inner
        add_result(slug, title)
    end
    return results
end

local function query_words(slug)
    local words = {}
    for w in norm_cmd(slug):gmatch("%S+") do
        words[#words + 1] = w
    end
    return words
end

local function pick_best_slug(results, query)
    if #results == 0 then return nil end
    local qwords = query_words(query)
    local best, best_score = results[1], -1
    for _, item in ipairs(results) do
        local text = norm_cmd((item.title or "") .. " " .. (item.author or "") .. " " ..
            (item.reader or "") .. " " .. (item.slug or ""))
        local score = 0
        for _, qw in ipairs(qwords) do
            if qw ~= "" then
                if text:find(qw, 1, true) then
                    score = score + 1
                end
            end
        end
        if score > best_score then
            best_score = score
            best = item
        end
    end
    return best
end

local function fetch_search(query, timeout_ms)
    if not source_enabled("aknigi24") then return nil, "Источник Aknigi24 выключен в настройках плагина." end
    local html, err = fetch_page("/search?q=" .. jarvis.urlencode(query), timeout_ms)
    if not html then return nil, err end
    local results = parse_search_results(html)
    if #results == 0 then return nil, "Ничего не найдено." end
    return results, nil
end

local function parse_book_page(html)
    local block = html:match('<script[^>]-id="player%-data"[^>]*>(.-)</script>')
    if not block then
        block = html:match("<script[^>]-id='player%-data'[^>]*>(.-)</script>")
    end
    if not block then return nil, "Не найден блок player-data" end
    local ok, data = pcall(jarvis.json.decode, block)
    if not ok or type(data) ~= "table" then
        return nil, "Некорректный JSON player-data"
    end
    if not data.bookId or not data.chapterBase or type(data.chapters) ~= "table" or #data.chapters == 0 then
        return nil, "В player-data нет нужных полей"
    end
    local chapter_ids = {}
    for _, chapter in ipairs(data.chapters) do
        local id = type(chapter) == "table" and tonumber(chapter.n) or nil
        if not id or id < 1 or id % 1 ~= 0 or chapter_ids[id] then
            return nil, "Некорректный список глав в player-data"
        end
        local duration = tonumber(chapter.d)
        if chapter.d ~= nil and (not duration or duration <= 0) then
            return nil, "Некорректная длительность главы"
        end
        chapter_ids[id] = true
    end
    local chapter_base = tostring(data.chapterBase)
    local host = chapter_base:match("^https://([^/%?#]+)")
    if not host or host:find("@", 1, true) then
        return nil, "Некорректный адрес аудиопотока"
    end
    local description = html:match('<meta[^>]-name="description"[^>]-content="([^"]*)"') or ""
    description = html_to_text(description)
    local cover = tostring(data.cover or "")
    if trim(cover) == "" then
        cover = html:match('<meta[^>]-property="og:image"[^>]-content="([^"]+)"')
            or html:match('<meta[^>]-content="([^"]+)"[^>]-property="og:image"')
            or html:match('<meta[^>]-name="twitter:image"[^>]-content="([^"]+)"')
            or ""
    end
    local author = description:match("[Аа]втор%s+([^,%.]+)") or ""
    local reader = description:match("читает%s+([^,%.]+)") or ""
    return {
        provider = "aknigi24",
        bookId = tostring(data.bookId),
        title = html_to_text(data.title or "Без названия"),
        author = trim(author),
        reader = trim(reader),
        url = tostring(data.url or ""),
        cover = normalize_cover_url(cover, BASE),
        chapterBase = chapter_base,
        chapters = data.chapters
    }, nil
end

local function fetch_book(slug)
    if not source_enabled("aknigi24") then return nil, "Источник Aknigi24 выключен в настройках плагина." end
    slug = tostring(slug or "")
    if slug == "" or not slug:match("^[%w%-]+$") then return nil, "Некорректный адрес книги" end
    local html, err = fetch_page("/book/" .. slug)
    if not html then return nil, err end
    local book, parse_err = parse_book_page(html)
    if book then book.slug = slug end
    return book, parse_err
end

local function fetch_book_by_id(book_id)
    if not source_enabled("aknigi24") then return nil, "Источник Aknigi24 выключен в настройках плагина." end
    book_id = tostring(book_id or "")
    if not book_id:match("^%d+$") then return nil, "Некорректный ID аудиокниги" end
    if current_book and current_book.provider ~= "knigavuhe" and tostring(current_book.bookId) == book_id then return current_book end

    local positions = prune_positions()
    local rec = positions[book_position_key({ provider = "aknigi24", bookId = book_id })] or positions[book_id]
    local slug = type(rec) == "table" and tostring(rec.slug or "") or ""
    if slug == "" and type(rec) == "table" then
        slug = tostring(rec.url or ""):match("/book/([%w%-]+)") or ""
    end
    if slug ~= "" then
        local book, err = fetch_book(slug)
        if book and tostring(book.bookId) == book_id then return book end
        if err then return nil, err end
    end

    local title = type(rec) == "table" and tostring(rec.title or "") or ""
    if title == "" then return nil, "Не удалось определить адрес аудиокниги" end
    local results, search_err = fetch_search(title)
    if not results then return nil, search_err end
    for _, result in ipairs(results) do
        local book = fetch_book(result.slug)
        if book and tostring(book.bookId) == book_id then return book end
    end
    return nil, "Книга не найдена в каталоге Aknigi24"
end

-- Поиск и загрузка книг с Akniga.me через данные страниц Inertia и JSON endpoint глав.

local function aknigame_items(value)
    if type(value) ~= "table" then return {} end
    if type(value.data) == "table" then return value.data end
    if type(value.items) == "table" then return value.items end
    return value
end

local function aknigame_people(value, role)
    local names = {}
    if type(value) == "string" and trim(value) ~= "" then
        return trim(value)
    elseif type(value) == "table" then
        for _, person in pairs(value) do
            if type(person) == "table" then
                local person_role = norm_cmd(person.role or person.type or person.pivot and person.pivot.role or "")
                local matches = role == nil or person_role == ""
                if role == "author" then
                    matches = matches or person_role:find("author", 1, true) ~= nil or person_role:find("writer", 1, true) ~= nil
                elseif role == "narrator" then
                    matches = matches or person_role:find("narrator", 1, true) ~= nil or person_role:find("reader", 1, true) ~= nil
                end
                local name = trim(person.name or person.title or "")
                if matches and name ~= "" then names[#names + 1] = name end
            elseif type(person) == "string" and trim(person) ~= "" then
                names[#names + 1] = trim(person)
            end
        end
    end
    table.sort(names)
    return table.concat(names, ", ")
end

local function aknigame_normalize_url(value)
    value = trim(value)
    if value == "" then return "" end
    if value:match("^//") then value = "https:" .. value end
    if value:match("^/") then value = AKNIGAME_BASE .. value end
    if not value:match("^https://") then return "" end
    local host = value:match("^https://([^/%?#]+)")
    if not host or host:find("@", 1, true) then return "" end
    host = host:lower()
    if host ~= "akniga.me" and not host:match("%.akniga%.me$") then return "" end
    return value
end

local function aknigame_is_incomplete(value)
    return value == false or value == 0 or value == "0" or value == "false"
end

local function fetch_aknigame_json(path, timeout_ms)
    if not source_enabled("aknigame") then
        return nil, "Источник Akniga.me выключен в настройках плагина."
    end
    local body, err = fetch_aknigame_page(path, timeout_ms)
    if not body then return nil, err end
    local ok, data = pcall(jarvis.json.decode, body)
    if ok and type(data) == "table" then return data end
    local page = body:match('data%-page="(.-)"') or body:match("data%-page='(.-)'")
    if not page then return nil, "В ответе Akniga.me нет данных страницы." end
    local page_ok, page_data = pcall(jarvis.json.decode, decode_html_entities(page))
    if not page_ok or type(page_data) ~= "table" then return nil, "Некорректные данные страницы Akniga.me." end
    return page_data
end

local function aknigame_search_result(item)
    if type(item) ~= "table" or aknigame_is_incomplete(item.complete) then return nil end
    local slug = tostring(item.url or item.slug or ""):match("/book/([%w%-_]+)") or tostring(item.slug or "")
    local id = tostring(item.id or "")
    if id == "" or not id:match("^%d+$") or slug == "" or not slug:match("^[%w%-_]+$") then return nil end
    local title = trim(item.name or item.title or "")
    if title == "" then return nil end
    local narrator = item.narrator_names or item.narrators or item.readers
    local reader = type(narrator) == "table" and aknigame_people(narrator) or trim(narrator)
    return {
        provider = "aknigame",
        bookId = id,
        slug = slug,
        title = html_to_text(title),
        author = aknigame_people(item.author_names or item.authors),
        reader = html_to_text(reader),
        cover = normalize_cover_url(item.preview or item.cover or "", AKNIGAME_BASE),
        duration = tonumber(item.duration) or 0,
        complete = true,
        url = AKNIGAME_BASE .. "/book/" .. slug
    }
end

local function fetch_aknigame_search(query, timeout_ms)
    local data, err = fetch_aknigame_json("/search?q=" .. jarvis.urlencode(query) .. "&type=books&page=1", timeout_ms)
    if not data then return nil, err end
    local props = type(data.props) == "table" and data.props or data
    local source_items = aknigame_items(props.result_albums or props.results or {})
    local results, seen = {}, {}
    for _, item in ipairs(source_items) do
        local result = aknigame_search_result(item)
        if result then
            local key = result.bookId .. ":" .. norm_cmd(result.reader)
            if not seen[key] then
                seen[key] = true
                results[#results + 1] = result
            end
            if #results >= MAX_AKNIGAME_RESULTS then break end
        end
    end
    return results, nil
end

local function aknigame_chapters(album_id, items, available_count)
    local chapters = {}
    local function append(source)
        for _, chapter in ipairs(aknigame_items(source)) do
            if type(chapter) == "table" then
                local id = tostring(chapter.id or "")
                local url = aknigame_normalize_url(chapter.play or chapter.url or "")
                local duration = tonumber(chapter.duration or chapter.d)
                if id:match("^%d+$") and url ~= "" and duration and duration > 0 then
                    chapters[#chapters + 1] = {
                        n = #chapters + 1,
                        fileId = id,
                        title = html_to_text(chapter.name or chapter.title or "Глава " .. tostring(#chapters + 1)),
                        url = url,
                        d = duration
                    }
                end
            end
        end
    end
    append(items)
    local available = tonumber(available_count)
    if available and #chapters < available then
        local data, err = fetch_aknigame_json("/akniga/books/" .. tostring(album_id) .. "/chapters")
        if type(data) == "table" then
            local remote = data.chapters or data.items or data
            if type(remote) == "table" and #aknigame_items(remote) > #chapters then
                chapters = {}
                append(remote)
            end
        elseif err then
            return chapters, "Не удалось загрузить полный список глав Akniga.me: " .. tostring(err)
        end
    end
    if available and #chapters < available then
        return chapters, "Akniga.me вернул только " .. tostring(#chapters) .. " из " .. tostring(available) .. " глав."
    end
    return chapters, nil
end

local function fetch_aknigame_book_by_slug(slug, expected_id)
    if not source_enabled("aknigame") then
        return nil, "Источник Akniga.me выключен в настройках плагина."
    end
    slug = tostring(slug or "")
    if slug == "" or not slug:match("^[%w%-_]+$") then return nil, "Некорректный адрес книги Akniga.me." end
    local data, err = fetch_aknigame_json("/book/" .. slug)
    if not data then return nil, err end
    local props = type(data.props) == "table" and data.props or data
    local album = type(props.album) == "table" and props.album or {}
    local id = tostring(album.id or props.album_id or expected_id or "")
    if id == "" or not id:match("^%d+$") or (expected_id and id ~= tostring(expected_id)) then
        return nil, "ID книги Akniga.me не совпал с результатом поиска."
    end
    local book_source = type(props.book_source) == "table" and props.book_source or {}
    local source_status = norm_cmd(book_source.status or "")
    local expected_count = tonumber(book_source.expected)
    local available_count = tonumber(book_source.available)
    if aknigame_is_incomplete(album.complete)
        or aknigame_is_incomplete(book_source.complete)
        or (source_status ~= "" and source_status ~= "complete")
        or (expected_count and available_count and available_count < expected_count) then
        return nil, "Полная версия книги недоступна на Akniga.me."
    end
    local items = props.items or props.chapters or {}
    local chapters, chapters_error = aknigame_chapters(id, items, available_count)
    if chapters_error then return nil, chapters_error end
    if #chapters == 0 then return nil, "На Akniga.me не найдены главы с аудиофайлами." end

    local people = type(props.book_people) == "table" and props.book_people or {}
    local author = aknigame_people(people.authors or album.authors or props.authors)
    local reader = aknigame_people(people.narrators or people.readers or album.narrators or props.narrators or props.readers)
    if author == "" then author = aknigame_people(people, "author") end
    if reader == "" then reader = aknigame_people(people, "narrator") end
    if author == "" then author = aknigame_people(album.authors or props.authors) end
    if reader == "" then reader = aknigame_people(album.narrators or props.narrators or props.readers) end
    local cover = album.preview or album.cover or props.preview or props.cover or ""
    return {
        provider = "aknigame",
        bookId = id,
        slug = slug,
        title = html_to_text(album.name or album.title or props.name or "Без названия"),
        author = html_to_text(author),
        reader = html_to_text(reader),
        url = AKNIGAME_BASE .. "/book/" .. slug,
        cover = normalize_cover_url(cover, AKNIGAME_BASE),
        chapters = chapters
    }, nil
end

local function fetch_aknigame_book_by_id(book_id, slug)
    book_id = tostring(book_id or "")
    if not book_id:match("^%d+$") then return nil, "Некорректный ID книги Akniga.me." end
    if current_book and current_book.provider == "aknigame" and tostring(current_book.bookId) == book_id then
        return current_book
    end
    local positions = prune_positions()
    local record = positions[book_position_key({ provider = "aknigame", bookId = book_id })]
    slug = tostring(slug or type(record) == "table" and record.slug or "")
    if slug == "" then return nil, "Не найден адрес книги Akniga.me." end
    return fetch_aknigame_book_by_slug(slug, book_id)
end

-- Поиск, выбор исполнения и загрузка метаданных Knigavuhe.org.

local function parse_knig_search_results(html)
    local results = {}
    local seen = {}
    local cursor = 1
    while true do
        local start_pos = html:find('<div class="bookitem"', cursor, true)
        if not start_pos then break end
        local next_pos = html:find('<div class="bookitem"', start_pos + 1, true)
        local block = html:sub(start_pos, next_pos and (next_pos - 1) or #html)
        cursor = next_pos or (#html + 1)

        local href = block:match('<a[^>]-class="bookitem_cover"[^>]-href="([^"]+)"')
            or block:match('<a[^>]-href="([^"]+)"[^>]-class="bookitem_cover"')
        local slug = href and href:match("/book/([%w%-]+)") or nil
        local title_html = block:match('<a[^>]-class="bookitem_name"[^>]*>(.-)</a>')
        local author_html = block:match('<span[^>]-class="bookitem_author"[^>]*>.-<a[^>]*>(.-)</a>')
        local reader_html = block:match('<span[^>]-class="bookitem_meta_label"[^>]*>%s*Читает%s*</span>.-<a[^>]*>(.-)</a>')
            or block:match('<span[^>]-class="bookitem_meta_label"[^>]*>%s*Читают%s*</span>.-<a[^>]*>(.-)</a>')
        local cover = block:match('<img[^>]-class="bookitem_cover_img"[^>]-src="([^"]+)"')
            or block:match('<img[^>]-src="([^"]+)"[^>]-class="bookitem_cover_img"')
        local book_id = cover and cover:match("/covers/(%d+)/") or (slug and slug:match("^(%d+)[%-]"))
        local title = html_to_text(title_html)
        if slug and book_id and title ~= "" and not seen[book_id] then
            seen[book_id] = true
            results[#results + 1] = {
                provider = "knigavuhe",
                bookId = tostring(book_id),
                slug = slug,
                title = title,
                author = html_to_text(author_html),
                reader = html_to_text(reader_html),
                cover = cover and decode_html_entities(cover) or ""
            }
        end
    end
    return results
end

local function fetch_knig_search(query, timeout_ms)
    if not source_enabled("knigavuhe") then return nil, "Источник Knigavuhe выключен в настройках плагина." end
    local html, err = fetch_knig_page("/search/?q=" .. jarvis.urlencode(query), timeout_ms)
    if not html then return nil, err end
    local results = parse_knig_search_results(html)
    if #results == 0 then return nil, "В Knigavuhe ничего не найдено." end
    return results, nil
end

local function collect_person_names(people)
    local names = {}
    if type(people) == "table" then
        for _, person in pairs(people) do
            if type(person) == "table" and type(person.name) == "string" and trim(person.name) ~= "" then
                names[#names + 1] = trim(person.name)
            end
        end
    end
    table.sort(names)
    return table.concat(names, ", ")
end

local function valid_knig_audio_url(url)
    url = tostring(url or "")
    local host = url:match("^https://([^/%?#]+)")
    return host ~= nil and (host == "knigavuhe.org" or host:match("%.knigavuhe%.org$") ~= nil)
end

local function fetch_knig_book_by_id(book_id, slug)
    if not source_enabled("knigavuhe") then return nil, "Источник Knigavuhe выключен в настройках плагина." end
    book_id = tostring(book_id or "")
    if not book_id:match("^%d+$") then return nil, "Некорректный ID книги Knigavuhe" end
    local body, err = fetch_knig_page("/ajax/book_data/" .. book_id .. "/")
    if not body then return nil, err end
    local ok, response = pcall(jarvis.json.decode, body)
    if not ok or type(response) ~= "table" then return nil, "Некорректный ответ Knigavuhe" end
    local result = type(response[2]) == "table" and response[2].result or response.result
    local data = type(result) == "table" and result.init_data or nil
    local source_book = type(data) == "table" and data.book or nil
    if type(source_book) ~= "table" or type(data.playlist) ~= "table" or #data.playlist == 0 then
        return nil, "У этой книги нет доступных аудиофайлов на Knigavuhe"
    end
    if tostring(source_book.id or data.id or "") ~= book_id then return nil, "ID книги Knigavuhe не совпал" end
    if source_book.blocked == true or source_book.partner_url ~= nil or source_book.intro_continuation_url ~= nil then
        return nil, "Knigavuhe не предоставляет полную версию этой книги для воспроизведения в плеере. Попробуйте найти её на другом источнике.", "restricted"
    end

    local chapters = {}
    local seen = {}
    for index, track in ipairs(data.playlist) do
        local id = type(track) == "table" and tonumber(track.id) or nil
        local url = type(track) == "table" and tostring(track.url or "") or ""
        local duration = type(track) == "table" and tonumber(track.duration) or nil
        if not id or id < 1 or id % 1 ~= 0 or seen[id] then
            return nil, "Некорректный список частей аудиокниги Knigavuhe"
        end
        if not valid_knig_audio_url(url) then return nil, "Некорректный адрес аудиопотока Knigavuhe" end
        if not duration or duration <= 0 then return nil, "Некорректная длительность части Knigavuhe" end
        seen[id] = true
        chapters[#chapters + 1] = {
            n = index,
            fileId = id,
            d = duration,
            title = html_to_text(track.title or "Часть " .. tostring(#chapters + 1)),
            url = url
        }
    end
    local canonical = tostring(source_book.url or ("/book/" .. tostring(slug or "") .. "/"))
    if canonical:sub(1, 1) == "/" then canonical = KNIG_BASE .. canonical end
    return {
        provider = "knigavuhe",
        bookId = book_id,
        slug = tostring(slug or canonical:match("/book/([%w%-]+)") or ""),
        title = html_to_text(source_book.name or "Без названия"),
        author = collect_person_names(source_book.authors),
        reader = collect_person_names(source_book.readers),
        url = canonical,
        cover = normalize_cover_url(source_book.cover_square or source_book.cover or "", KNIG_BASE),
        chapters = chapters
    }, nil
end

local function fetch_knig_book_by_slug(slug)
    if not source_enabled("knigavuhe") then return nil, "Источник Knigavuhe выключен в настройках плагина." end
    slug = tostring(slug or "")
    if slug == "" or not slug:match("^[%w%-]+$") then return nil, "Некорректный адрес книги Knigavuhe" end
    local html, err = fetch_knig_page("/book/" .. slug .. "/")
    if not html then return nil, err end
    local cover = html:match('<img[^>]-src="([^"]*/covers/[^" ]+)"')
    local book_id = cover and cover:match("/covers/(%d+)/") or slug:match("^(%d+)[%-]")
    if not book_id then return nil, "Не найден ID книги на странице Knigavuhe" end
    return fetch_knig_book_by_id(book_id, slug)
end

local function find_preferred_source_result(results, provider)
    local preferences = load_preferences()
    for _, result in ipairs(results) do
        local saved = preferences[preference_key(result)]
        if type(saved) == "table" and tostring(saved.bookId or "") == tostring(result.bookId) then
            if provider == nil or result.provider == provider then return result end
        end
    end
    return nil
end

-- ===== Воспроизведение =====

local function chapter_url(book, n)
    if book.provider == "knigavuhe" or book.provider == "aknigame" then
        for _, chapter in ipairs(book.chapters or {}) do
            if tonumber(chapter.n) == tonumber(n) then return chapter.url end
        end
        return nil
    end
    return book.chapterBase .. tostring(n)
end

local function chapter_title(book, n)
    if book.provider == "knigavuhe" or book.provider == "aknigame" then
        for _, chapter in ipairs(book.chapters or {}) do
            if tonumber(chapter.n) == tonumber(n) then return tostring(chapter.title or "Часть") end
        end
    end
    return "Глава " .. tostring(n) .. " из " .. tostring(type(book.chapters) == "table" and #book.chapters or 0)
end

local function chapter_duration(book, n)
    if type(book.chapters) ~= "table" then return nil end
    for _, c in ipairs(book.chapters) do
        if tonumber(c.n) == tonumber(n) then
            return tonumber(c.d)
        end
    end
    return nil
end

local function chapter_ids(book)
    local ids = {}
    if type(book.chapters) == "table" then
        for _, chapter in ipairs(book.chapters) do
            local id = type(chapter) == "table" and tonumber(chapter.n) or nil
            if id then ids[#ids + 1] = id end
        end
    end
    table.sort(ids)
    return ids
end

local function has_chapter(book, n)
    for _, chapter in ipairs(chapter_ids(book)) do
        if chapter == tonumber(n) then return true end
    end
    return false
end

local function chapter_count(book)
    return #chapter_ids(book)
end
local function chapter_queue(book)
    local items = {}
    if not book then return items end
    local ids = chapter_ids(book)
    local total = #ids
    for _, id in ipairs(ids) do
        if id ~= tonumber(book.chapter) then
            items[#items + 1] = {
                ID = "audiobooks-dev-chapter:" .. tostring(book.provider or "aknigi24") .. ":" .. tostring(book.bookId) .. ":" .. tostring(id),
                Title = (book.provider == "knigavuhe" or book.provider == "aknigame") and chapter_title(book, id)
                    or ("Глава " .. tostring(id) .. " из " .. tostring(total)),
                Author = (book.provider == "knigavuhe" or book.provider == "aknigame")
                    and (tostring(book.author or "") .. (book.reader and book.reader ~= "" and (" · читает " .. book.reader) or ""))
                    or tostring(book.title or ""),
                Album = "Аудиокнига",
                Duration = chapter_duration(book, id) or 0,
                Art = tostring(book.cover or ""),
                Thumb = tostring(book.cover or ""),
                Url = tostring(book.url or ""),
                source = "audiobooks-snr93"
            }
        end
    end
    return items
end

local function adjacent_chapter(book, current, direction)
    local ids = chapter_ids(book)
    for index, id in ipairs(ids) do
        if id == tonumber(current) then return ids[index + direction] end
    end
    return nil
end

local function stop_audio()
    pcall(jarvis.audio.stop)
end

local function read_audio_state()
    local ok, audio = pcall(jarvis.audio.state)
    if not ok or type(audio) ~= "table" then return {}, false end
    local generation = tonumber(audio.generation)
    if current_book and not is_paused and generation ~= nil and generation == tonumber(current_book.generation) then
        return audio, true
    end
    return audio, false
end

local PLAYBACK_START_TIMEOUT_MS = 5000
local PLAYBACK_START_CHECK_MS = 100
local PLAYBACK_CONFIRMATION_TTL_MS = 30000
local PLAYBACK_PENDING_MESSAGE = "Запуск ещё проверяется. Плеер буферизуется; проверь статус воспроизведения и не запускай книгу повторно."

local function audio_playback_started(audio, pending)
    if type(audio) ~= "table" or audio.ended == true then return false end
    if audio.playing == true then return true end

    local pos = tonumber(audio.pos)
    local start_pos = tonumber(pending and pending.start_pos)
    if pos and start_pos and pos > start_pos + 0.2 then return true end

    return audio.active == true and audio.buffering ~= true
end

local function is_playback_pending_error(err)
    return type(err) == "string" and err:sub(1, #PLAYBACK_PENDING_MESSAGE) == PLAYBACK_PENDING_MESSAGE
end

local function finish_pending_playback(generation, status, message, audio)
    local pending = pending_playback
    if type(pending) ~= "table" or tonumber(pending.generation) ~= tonumber(generation) then return end
    if pending.timer_id then
        pcall(jarvis.timers.cancel, pending.timer_id)
        pending.timer_id = nil
    end
    pending.status = status
    pending.message = message
    pending.finished_at = jarvis.now()
    if status == "playing" and current_book and tonumber(current_book.generation) == tonumber(generation) then
        current_book.pos = tonumber(audio and audio.pos) or current_book.pos or 0
        set_position(current_book, current_book.chapter, current_book.pos)
        close_active_dialog()
    elseif status == "failed" and current_book and tonumber(current_book.generation) == tonumber(generation) then
        current_book = nil
        is_paused = false
    end
end

local function poll_pending_playback(generation)
    local pending = pending_playback
    if type(pending) ~= "table" or tonumber(pending.generation) ~= tonumber(generation) or pending.status ~= "pending" then return end

    local ok, audio = pcall(jarvis.audio.state)
    if not ok or type(audio) ~= "table" then
        pending.last_error = "Не удалось прочитать состояние плеера."
    elseif tonumber(audio.generation) == tonumber(generation) then
        if audio_playback_started(audio, pending) then
            finish_pending_playback(generation, "playing", "Плеер подтвердил начало воспроизведения.", audio)
            return
        end
        local detail = trim(audio.error)
        if audio.ended == true or detail ~= "" then
            finish_pending_playback(generation, "failed", detail ~= "" and detail or "Поток завершился до начала воспроизведения.", audio)
            return
        end
        pending.last_error = audio.buffering == true and "Плеер всё ещё буферизуется." or "Плеер ещё не подтвердил начало потока."
    elseif tonumber(audio.generation) then
        finish_pending_playback(generation, "failed", "Запуск аудиокниги был заменён другим воспроизведением.")
        return
    end

    if jarvis.now() >= pending.deadline then
        local _, owned = read_audio_state()
        if owned then stop_audio() end
        finish_pending_playback(generation, "failed", "Плеер не подтвердил начало аудиопотока за 5 секунд. " .. tostring(pending.last_error or ""))
        return
    end

    if pending.timer_id then return end
    local scheduled, timer_id = pcall(jarvis.timers.after, PLAYBACK_START_CHECK_MS, function()
        local active = pending_playback
        if type(active) == "table" and tonumber(active.generation) == tonumber(generation) then
            active.timer_id = nil
        end
        poll_pending_playback(generation)
    end)
    if scheduled then
        pending.timer_id = timer_id
    else
        finish_pending_playback(generation, "failed", "Не удалось запланировать проверку плеера: " .. tostring(timer_id))
    end
end

local function begin_pending_playback(generation)
    pending_playback = {
        generation = generation,
        deadline = jarvis.now() + PLAYBACK_START_TIMEOUT_MS,
        status = "pending",
        book = current_book,
        start_pos = tonumber(current_book and current_book.pos) or 0
    }
    local scheduled, timer_id = pcall(jarvis.timers.after, PLAYBACK_START_CHECK_MS, function()
        local active = pending_playback
        if type(active) == "table" and tonumber(active.generation) == tonumber(generation) then
            active.timer_id = nil
        end
        poll_pending_playback(generation)
    end)
    if scheduled then
        pending_playback.timer_id = timer_id
    else
        pending_playback = nil
        return nil, "Не удалось запланировать проверку плеера: " .. tostring(timer_id)
    end
    return true, nil
end

local function pending_playback_status(scope)
    local pending = pending_playback
    if type(pending) ~= "table" then return "Нет ожидающего подтверждения запуска аудиокниги." end
    if pending.status ~= "pending" and tonumber(pending.finished_at)
        and jarvis.now() - pending.finished_at > PLAYBACK_CONFIRMATION_TTL_MS then
        pending_playback = nil
        return "Срок хранения результата запуска истёк."
    end
    local book = pending.book
    if type(book) ~= "table" or book_scope(book) ~= scope then
        return "Для этого профиля нет ожидающего подтверждения запуска аудиокниги."
    end
    if pending.status == "playing" then
        return "Подтверждено: «" .. tostring(book.title or "Аудиокнига") .. "» играет, глава " .. tostring(book.chapter or 1) .. "."
    end
    if pending.status == "failed" then
        return "Запуск не состоялся: " .. tostring(pending.message or "плеер не подтвердил воспроизведение.")
    end
    poll_pending_playback(pending.generation)
    if pending.status == "playing" then
        return "Подтверждено: «" .. tostring(book.title or "Аудиокнига") .. "» играет, глава " .. tostring(book.chapter or 1) .. "."
    end
    if pending.status == "failed" then
        return "Запуск не состоялся: " .. tostring(pending.message or "плеер не подтвердил воспроизведение.")
    end
    return tostring(pending.last_error or "Плеер ещё запускает аудиопоток.") .. " Подожди немного и проверь снова; не запускай книгу повторно."
end

local function save_live_position(audio)
    if not current_book or is_paused then return end
    local pos = tonumber(audio and audio.pos)
    if not pos then return end
    current_book.pos = math.max(0, pos)
    set_position(current_book, current_book.chapter, current_book.pos)
end

local function current_book_matches_active_speaker()
    return current_book ~= nil and book_scope(current_book) == active_scope()
end

local function pause_current()
    if not current_book_matches_active_speaker() then return false end
    local audio, owned = read_audio_state()
    if not current_book then return false end
    if owned then save_live_position(audio); stop_audio() end
    is_paused = true
    return true
end

local function stop_current(force)
    if not current_book then return false end
    if force ~= true and not current_book_matches_active_speaker() then return false end
    local audio, owned = read_audio_state()
    if owned then save_live_position(audio); stop_audio() end
    current_book = nil
    is_paused = false
    pending_playback = nil
    audiobook_playlist_queue = nil
    return true
end

local function close_active_dialog()
    if jarvis.dialog and jarvis.dialog.close then
        pcall(jarvis.dialog.close)
    end
end

local function fetch_fresh_book(book)
    if type(book) ~= "table" then return nil, "Не удалось определить аудиокнигу." end
    if not source_enabled(book.provider or "aknigi24") then
        return nil, "Источник " .. source_label(book.provider) .. " выключен в настройках плагина."
    end
    if book.provider == "knigavuhe" then
        return fetch_knig_book_by_id(book.bookId, book.slug)
    end
    if book.provider == "aknigame" then
        return fetch_aknigame_book_by_id(book.bookId, book.slug)
    end
    if type(book.slug) == "string" and book.slug ~= "" then
        return fetch_book(book.slug)
    end
    return fetch_book_by_id(book.bookId)
end

local function play_chapter(book, chapter_num, pos, skip_start_refresh, recovery_attempted, verify_start)
    if not book.speaker_scope_bound and book.speaker_id == nil and current_book
        and tostring(current_book.bookId) == tostring(book.bookId)
        and (current_book.provider or "aknigi24") == (book.provider or "aknigi24") then
        book.speaker_id = current_book.speaker_id
        book.speaker_scope_bound = current_book.speaker_scope_bound == true
    end
    if not book.speaker_scope_bound then
        book.speaker_id = active_speaker_id
        book.speaker_scope_bound = true
    end
    if not source_enabled(book.provider or "aknigi24") then
        return nil, "Источник " .. source_label(book.provider or "aknigi24") .. " выключен в настройках плагина."
    end
    local url = chapter_url(book, chapter_num)
    if type(url) ~= "string" or url == "" then
        if not skip_start_refresh then
            local fresh, refresh_err = fetch_fresh_book(book)
            if fresh and has_chapter(fresh, chapter_num) then
                return play_chapter(fresh, chapter_num, pos, true, false, verify_start)
            end
            return nil, refresh_err or "Не найден аудиофайл выбранной главы."
        end
        return nil, "Не найден аудиофайл выбранной главы."
    end
    local dur = chapter_duration(book, chapter_num)
    dev_log("play_chapter book=" .. tostring(book.bookId) .. " ch=" .. tostring(chapter_num) .. " pos=" .. tostring(pos))
    pending_playback = nil
    local ok, result = pcall(jarvis.audio.play, url, {
        start_sec = tonumber(pos) or 0,
        duration = dur
    })
    if not ok or type(result) ~= "table" or result.ok == false or tonumber(result.generation) == nil then
        if ok and type(result) == "table" and result.ok ~= false then stop_audio() end
        local reason = type(result) == "table" and result.error or nil
        if not skip_start_refresh then
            local fresh, refresh_err = fetch_fresh_book(book)
            if fresh and has_chapter(fresh, chapter_num) then
                local msg, retry_err = play_chapter(fresh, chapter_num, pos, true, false, verify_start)
                if msg then return msg, nil end
                reason = retry_err or reason
            elseif refresh_err then
                reason = tostring(reason or "") .. (reason and "; " or "") .. tostring(refresh_err)
            end
        end
        return nil, reason and ("Не удалось запустить воспроизведение: " .. tostring(reason))
            or "Не удалось запустить воспроизведение. Проверьте доступность хоста аудиопотока в network_allow."
    end
    pending_playback = nil
    current_book = {
        bookId = book.bookId,
        provider = book.provider or "aknigi24",
        title = book.title,
        author = book.author or "",
        reader = book.reader or "",
        slug = book.slug,
        url = book.url,
        cover = book.cover,
        speaker_id = book.speaker_id,
        speaker_scope_bound = true,
        chapterBase = book.chapterBase,
        chapters = book.chapters,
        chapter = tonumber(chapter_num) or 1,
        pos = tonumber(pos) or 0,
        generation = tonumber(result.generation),
        finished = false,
        refresh_attempted = recovery_attempted == true,
        last_error = ""
    }
    is_paused = false
    if verify_start == true then
        local audio, owned = read_audio_state()
        if owned and audio_playback_started(audio, { start_pos = tonumber(pos) or 0 }) then
            current_book.pos = tonumber(audio.pos) or current_book.pos
        elseif owned and (audio.ended == true or trim(audio.error) ~= "") then
            local reason = trim(audio.error)
            if owned then stop_audio() end
            current_book = nil
            is_paused = false
            return nil, "Не удалось подтвердить запуск аудиокниги: " ..
                (reason ~= "" and reason or "Поток завершился до начала воспроизведения.")
        else
            local pending_started, pending_error = begin_pending_playback(current_book.generation)
            if pending_error then
                local _, still_owned = read_audio_state()
                if still_owned then stop_audio() end
                current_book = nil
                is_paused = false
                return nil, "Не удалось подтвердить запуск аудиокниги: " .. tostring(pending_error)
            end
            if not pending_started then
                current_book = nil
                is_paused = false
                return nil, "Не удалось запланировать проверку запуска плеера."
            end
            set_position(current_book, current_book.chapter, current_book.pos)
            if current_book.provider == "knigavuhe" or current_book.provider == "aknigame" then
                remember_preference(current_book)
            end
            return nil, PLAYBACK_PENDING_MESSAGE
        end
    end
    set_position(current_book, current_book.chapter, current_book.pos)
    if current_book.provider == "knigavuhe" or current_book.provider == "aknigame" then
        remember_preference(current_book)
    end
    return "Включаю «" .. book.title .. "»" ..
        (book.reader and book.reader ~= "" and (", читает " .. book.reader) or "") ..
        ", " .. chapter_title(book, chapter_num) .. ".", nil
end

local function seek_target(book, chapter_num, current_pos, delta, current_duration)
    local ids = chapter_ids(book)
    local index = nil
    for i, id in ipairs(ids) do
        if id == tonumber(chapter_num) then
            index = i
            break
        end
    end
    if not index then return nil, nil, "Не найдена текущая глава." end
    local current_index = index

    local target = (tonumber(current_pos) or 0) + (tonumber(delta) or 0)
    while target < 0 and index > 1 do
        local previous_duration = chapter_duration(book, ids[index - 1])
        if not previous_duration or previous_duration <= 0 then
            return nil, nil, "Не могу перемотать назад через главу без длительности."
        end
        index = index - 1
        target = previous_duration + target
    end
    if target < 0 then target = 0 end

    local duration = chapter_duration(book, ids[index])
    if index == current_index and tonumber(current_duration) and tonumber(current_duration) > 0 then
        duration = tonumber(current_duration)
    end
    while duration and duration > 0 and target >= duration and index < #ids do
        target = target - duration
        index = index + 1
        duration = chapter_duration(book, ids[index])
        if (not duration or duration <= 0) and target > 0 then
            return nil, nil, "Не могу перемотать вперёд через главу без длительности."
        end
    end
    if duration and duration > 0 and index == #ids and target >= duration then
        target = math.max(0, duration - 1)
    end
    return ids[index], target, nil
end

local function seek_current(delta, verify_start)
    if not current_book_matches_active_speaker() then return nil, "Для этого пользователя аудиокнига не играет." end
    local audio, owned = read_audio_state()
    if not current_book then return nil, "Аудиокнига больше не активна." end
    local current_pos = owned and (tonumber(audio.pos) or current_book.pos or 0) or (current_book.pos or 0)
    local duration = owned and tonumber(audio.dur) or nil
    local chapter, pos, err = seek_target(current_book, current_book.chapter, current_pos, delta, duration)
    if not chapter then return nil, err end

    if is_paused then
        current_book.chapter = chapter
        current_book.pos = pos
        current_book.finished = false
        current_book.last_error = ""
        set_position(current_book, chapter, pos)
        return "Перемотал " .. (tonumber(delta) < 0 and "назад" or "вперёд") ..
            " на " .. tostring(math.floor(math.abs(tonumber(delta) or 0))) .. " секунд.", nil
    end

    local _, play_err = play_chapter(current_book, chapter, pos, false, false, verify_start == true)
    if play_err then return nil, play_err end
    return "Перемотал " .. (tonumber(delta) < 0 and "назад" or "вперёд") ..
        " на " .. tostring(math.floor(math.abs(tonumber(delta) or 0))) .. " секунд.", nil
end

local function saved_scope_for_book(book)
    local key = book_position_key(book)
    -- Вызов play_music от ИИ не передаёт голос. Если книга уже слушалась
    -- без профиля, продолжение должно сохранить именно эту область истории.
    if type(prune_positions(SHARED_SCOPE)[key]) == "table" then return SHARED_SCOPE end

    local selected_scope, selected_updated = nil, -1
    for _, speaker in ipairs(known_speakers()) do
        local record = prune_positions(speaker.id)[key]
        if type(record) == "table" then
            local updated = tonumber(record.updated) or 0
            if selected_scope == nil or updated > selected_updated then
                selected_scope = speaker.id
                selected_updated = updated
            end
        end
    end
    if selected_scope ~= nil then return selected_scope end
    return active_scope()
end

local function start_book(book, from_position, speaker_scope, keep_playlist_queue)
    if speaker_scope == nil then
        speaker_scope = active_speaker_id or saved_scope_for_book(book)
    end
    if type(pending_playback) == "table" and pending_playback.status == "pending"
        and type(pending_playback.book) == "table"
        and book_position_key(pending_playback.book) == book_position_key(book)
        and book_scope(pending_playback.book) == speaker_scope then
        return nil, PLAYBACK_PENDING_MESSAGE
    end
    book.speaker_id = scope_user_id(speaker_scope)
    book.speaker_scope_bound = true
    local map = prune_positions(speaker_scope)
    local rec = map[book_position_key(book)]
    local chapter = chapter_ids(book)[1] or 1
    local pos = 0
    if from_position and type(rec) == "table" then
        chapter = tonumber(rec.chapter) or chapter
        pos = math.max(0, (tonumber(rec.pos) or 0) - 10)
        if not has_chapter(book, chapter) then
            local ids = chapter_ids(book)
            chapter = ids[1] or 1
            pos = 0
        end
        local duration = chapter_duration(book, chapter)
        if duration and pos >= duration then pos = math.max(0, duration - 1) end
    end
    if keep_playlist_queue ~= true then audiobook_playlist_queue = nil end
    local message, err = play_chapter(book, chapter, pos, false, false, true)
    if message then close_active_dialog() end
    return message, err
end

local function advance_playlist_queue(completed_scope)
    local queue = audiobook_playlist_queue
    if type(queue) ~= "table" or queue.scope ~= completed_scope then return false end
    queue.index = (tonumber(queue.index) or 0) + 1
    local record = type(queue.records) == "table" and queue.records[queue.index] or nil
    if type(record) ~= "table" then
        audiobook_playlist_queue = nil
        return false
    end
    local book, err = fetch_fresh_book(record)
    if not book then
        audiobook_playlist_queue = nil
        pcall(jarvis.status, "Не удалось продолжить плейлист книг: " .. tostring(err or "книга недоступна"))
        return false
    end
    book.speaker_id = scope_user_id(queue.scope)
    book.speaker_scope_bound = true
    local _, play_err = start_book(book, true, queue.scope, true)
    if play_err and not is_playback_pending_error(play_err) then
        audiobook_playlist_queue = nil
        pcall(jarvis.status, "Не удалось продолжить плейлист книг: " .. tostring(play_err))
        return false
    end
    return true
end

local function resume_book()
    local owns_current_book = current_book and book_scope(current_book) == active_scope()
    if owns_current_book and type(pending_playback) == "table" and pending_playback.status == "pending"
        and tonumber(pending_playback.generation) == tonumber(current_book.generation) then
        return nil, PLAYBACK_PENDING_MESSAGE
    end
    if owns_current_book and current_book.finished then
        local book, err = fetch_fresh_book(current_book)
        if not book then return nil, err end
        local first_chapter = chapter_ids(book)[1] or 1
        local message, play_err = play_chapter(book, first_chapter, 0, false, false, true)
        if message then close_active_dialog() end
        return message, play_err
    end
    if owns_current_book then
        local audio, owned = read_audio_state()
        if not is_paused and owned and audio.playing == true then
            return "Аудиокнига уже играет.", nil
        end
        local pos = math.max(0, (tonumber(current_book.pos) or 0) - 10)
        local book, err = fetch_fresh_book(current_book)
        if not book then return nil, err end
        if not has_chapter(book, current_book.chapter) then
            return nil, "Сохранённая глава больше недоступна."
        end
        local message, play_err = play_chapter(book, current_book.chapter, pos, false, false, true)
        if message then close_active_dialog() end
        return message, play_err
    end

    local positions = prune_positions(active_scope())
    local latest_id, latest_updated = nil, -1
    local latest_rec = nil
    for book_id, rec in pairs(positions) do
        if type(rec) == "table" then
            local updated = tonumber(rec.updated) or 0
            if updated > latest_updated then
                latest_id, latest_updated = tostring(book_id), updated
                latest_rec = rec
            end
        end
    end
    if not latest_id then return nil, "Нет сохранённой аудиокниги для продолжения." end
    if not source_enabled(type(latest_rec) == "table" and latest_rec.provider or "aknigi24") then
        local provider = type(latest_rec) == "table" and latest_rec.provider or "aknigi24"
        return nil, "Источник " .. source_label(provider) .. " выключен в настройках плагина."
    end
    local book, err
    if type(latest_rec) == "table" and latest_rec.provider == "knigavuhe" then
        book, err = fetch_knig_book_by_id(latest_rec.bookId or latest_id, latest_rec.slug)
    elseif type(latest_rec) == "table" and latest_rec.provider == "aknigame" then
        book, err = fetch_aknigame_book_by_id(latest_rec.bookId or latest_id, latest_rec.slug)
    else
        book, err = fetch_book_by_id(latest_rec and (latest_rec.bookId or latest_id) or latest_id)
    end
    if not book then return nil, err end
    book.speaker_id = active_speaker_id
    book.speaker_scope_bound = true
    return start_book(book, true)
end

local function recover_failed_stream(audio)
    if not current_book then return end
    local failed_generation = tonumber(audio and audio.generation)
    if failed_generation and current_book.last_error_generation == failed_generation then return end
    current_book.last_error_generation = failed_generation
    local pos = math.max(0, tonumber(audio and audio.pos) or current_book.pos or 0)
    current_book.pos = pos
    set_position(current_book, current_book.chapter, pos)

    if current_book.refresh_attempted then
        current_book.last_error = "свежая аудиоссылка тоже не запустилась"
        is_paused = true
        pcall(jarvis.status, "Не удалось восстановить аудиопоток. Скажите «продолжи», чтобы попробовать снова.")
        return
    end

    local book, refresh_err = fetch_fresh_book(current_book)
    if book and has_chapter(book, current_book.chapter) then
        local chapter = current_book.chapter
        local msg, play_err = play_chapter(book, chapter, pos, true, true)
        if msg then
            current_book.last_error = ""
            dev_log("refreshed expired audio URL for chapter " .. tostring(chapter))
            return
        end
        refresh_err = play_err
    end

    current_book.last_error = "не удалось обновить аудиоссылку"
    dev_log("audio URL refresh failed: " .. tostring(refresh_err or audio.error or "unknown error"))
    is_paused = true
    set_position(current_book, current_book.chapter, pos)
    pcall(jarvis.status, "Не удалось обновить ссылку на аудиокнигу. Скажите «продолжи», чтобы попробовать снова.")
end

local function next_chapter(force)
    if force ~= true and not current_book_matches_active_speaker() then return nil, "Для этого пользователя аудиокнига не играет." end
    if not is_paused then
        local _, owned = read_audio_state()
        if not owned then return nil, "Аудиокнига больше не активна." end
    end
    local n = adjacent_chapter(current_book, current_book.chapter, 1)
    if not n then
        return nil, "Это последняя глава."
    end
    return play_chapter(current_book, n, 0)
end

local function prev_chapter()
    if not current_book_matches_active_speaker() then return nil, "Для этого пользователя аудиокнига не играет." end
    if not is_paused then
        local _, owned = read_audio_state()
        if not owned then return nil, "Аудиокнига больше не активна." end
    end
    local n = adjacent_chapter(current_book, current_book.chapter, -1)
    if not n then return nil, "Это первая глава." end
    return play_chapter(current_book, n, 0)
end

-- ===== Таймер =====

local function ensure_watch_timer()
    if watch_timer_id ~= nil or not jarvis.timers or not jarvis.timers.every then return end
    local ok, id = pcall(jarvis.timers.every, 5000, function()
        if not current_book or current_book.finished or is_paused or advancing then return end
        local audio, owned = read_audio_state()
        if not owned then return end
        local pos = tonumber(audio.pos) or 0
        local now = math.floor(jarvis.now() / 1000)
        if now - last_save_at < 5 then return end
        last_save_at = now
        set_position(current_book, current_book.chapter, pos)
        current_book.pos = pos

        if audio.playing == true and current_book.refresh_attempted then
            current_book.refresh_attempted = false
        end

        if audio.ended == true and not advancing then
            advancing = true
            local audio_error = trim(audio.error or "")
            if audio_error ~= "" then
                recover_failed_stream(audio)
            else
                mark_chapter_completed(current_book, current_book.chapter)
                if not adjacent_chapter(current_book, current_book.chapter, 1) then
                    clear_position(current_book)
                    if not advance_playlist_queue(book_scope(current_book)) then
                        current_book.finished = true
                    end
                else
                    local _, err = next_chapter(true)
                    if err then dev_log("chapter auto-advance failed: " .. tostring(err)) end
                end
            end
            advancing = false
        end
    end)
    if ok then watch_timer_id = id end
end

-- ===== Тексты =====

local pending_book_followup = nil
local BOOK_FOLLOWUP_TTL_MS = 45000
local CONFIRM_DIALOG_RETRY_MS = 500
local MAX_CONFIRM_DIALOG_ATTEMPTS = 4

local function now_playing_text(scope)
    scope = scope or active_scope()
    if not current_book or book_scope(current_book) ~= scope then
        return "Для этого пользователя аудиокнига не играет."
    end
    if type(pending_playback) == "table" and pending_playback.status == "pending"
        and tonumber(pending_playback.generation) == tonumber(current_book.generation) then
        return "Запуск «" .. tostring(current_book.title or "аудиокниги") .. "» ещё проверяется: плеер буферизуется."
    end
    local audio, owned = read_audio_state()
    if not current_book then return "Аудиокнига не играет." end
    local pos = owned and (tonumber(audio.pos) or current_book.pos or 0) or (current_book.pos or 0)
    local status = is_paused and "На паузе: «" or "Играет «"
    local people = current_book.author or ""
    if current_book.reader and current_book.reader ~= "" then
        people = people .. (people ~= "" and "; " or "") .. "читает " .. current_book.reader
    end
    if people ~= "" then people = " — " .. people end
    return status .. current_book.title .. "»" .. people .. ", " ..
        chapter_title(current_book, current_book.chapter) .. ", позиция " .. tostring(math.floor(pos)) .. " секунд." ..
        (current_book.last_error and current_book.last_error ~= "" and (" Ошибка потока: " .. current_book.last_error .. ".") or "")
end

local function profile_scope_for_tool(args, ctx)
    if #known_speakers() == 0 then return SHARED_SCOPE end
    local recognized = type(ctx) == "table" and type(ctx.speaker) == "table" and ctx.speaker or nil
    if recognized then
        local speaker_id = valid_speaker_id(recognized.id)
        local configured = false
        for _, speaker in ipairs(known_speakers()) do
            if speaker.id == speaker_id then configured = true break end
        end
        if configured then
            dialog_speaker_id = speaker_id
            active_speaker_id = speaker_id
            return speaker_id
        end
        close_active_dialog()
        return nil
    end
    -- Межплагинный контекст не содержит голос собеседника и не должен брать
    -- профиль из прежнего диалога или из аргументов инструмента.
    if ctx ~= nil then
        close_active_dialog()
        return nil
    end
    local name = type(args) == "table" and args.profile_name or nil
    local speaker_id = speaker_id_by_name(name)
    if speaker_id then
        dialog_speaker_id = speaker_id
        active_speaker_id = speaker_id
        return speaker_id
    end
    if valid_speaker_id(dialog_speaker_id) then return dialog_speaker_id end
    if valid_speaker_id(active_speaker_id) then return active_speaker_id end
    close_active_dialog()
    return nil
end

local function parse_seek_command(query)
    local rest = query:match("^перемотай%s+(.+)$") or query:match("^отмотай%s+(.+)$")
    if not rest then return nil end
    local backward = rest:find("назад", 1, true) ~= nil
    local forward = rest:find("вперед", 1, true) ~= nil
    if not backward and not forward and not rest:match("^на%s+") then return nil end

    local amount = tonumber(rest:match("(%d+)%s*секунд"))
    local multiplier = 1
    if not amount then
        amount = tonumber(rest:match("(%d+)%s*минут"))
        if amount then multiplier = 60 end
    end
    if not amount then
        amount = tonumber(rest:match("(%d+)%s*час"))
        if amount then multiplier = 3600 end
    end
    if not amount and rest:find("час", 1, true) then
        amount = 1
        multiplier = 3600
    elseif not amount and rest:find("минут", 1, true) then
        amount = 1
        multiplier = 60
    end
    if not amount then amount = tonumber(rest:match("на%s+(%d+)")) end
    amount = math.min(math.max(amount or 30, 1), 43200) * multiplier
    return backward and -amount or amount
end

local function exact_title_matches(query, items)
    local normalized_query = norm_cmd(query)
    if normalized_query == "" or type(items) ~= "table" then return {} end

    local matches = {}
    for _, item in ipairs(items) do
        if type(item) == "table" and norm_cmd(item.title or "") == normalized_query then
            matches[#matches + 1] = item
        end
    end
    return matches
end

local function search_books(query, options)
    local fast_search = type(options) == "table" and options.fast == true
    local timeout_ms = fast_search and 3500 or nil
    local results = {}
    local enabled_sources = 0
    local restricted_knig_count = 0
    if source_enabled("aknigi24") then
        enabled_sources = enabled_sources + 1
        local aknigi = fetch_search(query, timeout_ms)
        if type(aknigi) == "table" then
            for _, item in ipairs(aknigi) do
                item.provider = "aknigi24"
                results[#results + 1] = item
            end
            if fast_search then
                local exact = exact_title_matches(query, aknigi)
                if #exact > 0 then return exact, nil end
            end
        end
    end
    if source_enabled("knigavuhe") then
        enabled_sources = enabled_sources + 1
        local knig = fetch_knig_search(query, timeout_ms)
        if type(knig) == "table" then
            local checked = 0
            local provider_results = {}
            for _, item in ipairs(knig) do
                if checked >= MAX_KNIG_RESULTS then break end
                checked = checked + 1
                if fast_search then
                    results[#results + 1] = item
                    provider_results[#provider_results + 1] = item
                else
                    local book, _, availability = fetch_knig_book_by_id(item.bookId, item.slug)
                    if book then
                        results[#results + 1] = book
                    elseif availability == "restricted" then
                        restricted_knig_count = restricted_knig_count + 1
                    else
                        results[#results + 1] = item
                    end
                end
            end
            if fast_search then
                local exact = exact_title_matches(query, provider_results)
                if #exact > 0 then return exact, nil end
            end
        end
    end
    if source_enabled("aknigame") then
        enabled_sources = enabled_sources + 1
        local aknigame = fetch_aknigame_search(query, timeout_ms)
        if type(aknigame) == "table" then
            local checked = 0
            for _, item in ipairs(aknigame) do
                if checked >= MAX_AKNIGAME_RESULTS then break end
                checked = checked + 1
                results[#results + 1] = item
            end
            if fast_search then
                local exact = exact_title_matches(query, aknigame)
                if #exact > 0 then return exact, nil end
            end
        end
    end
    if enabled_sources == 0 then return nil, "Все источники аудиокниг выключены в настройках плагина." end
    if #results == 0 and restricted_knig_count > 0 then
        return nil, "Найденные книги Knigavuhe недоступны для бесплатного воспроизведения в плеере."
    end
    if #results == 0 then return nil, "Ничего не найдено ни на Aknigi24, ни на Knigavuhe, ни на Akniga.me." end
    return results, nil
end

local function search_relevance(query, item)
    local normalized_query = norm_cmd(query)
    local title = norm_cmd(item.title or "")
    local metadata = norm_cmd(tostring(item.author or "") .. " " .. tostring(item.reader or ""))
    if normalized_query == "" or title == "" then return 0 end

    if title == normalized_query then return 10000 end
    if title:sub(1, #normalized_query + 1) == normalized_query .. " " then return 9000 end
    if title:find(normalized_query, 1, true) then return 8000 end

    local total, title_matches, metadata_matches = 0, 0, 0
    for word in normalized_query:gmatch("%S+") do
        total = total + 1
        if title:find(word, 1, true) then
            title_matches = title_matches + 1
        elseif metadata:find(word, 1, true) then
            metadata_matches = metadata_matches + 1
        end
    end
    if total == 0 then return 0 end

    local score = title_matches * 1000 + metadata_matches * 100
    if title_matches == total then score = score + 5000 end
    return score
end

local function sort_search_results(query, results)
    local ranked = {}
    for index, item in ipairs(results) do
        ranked[#ranked + 1] = {
            item = item,
            index = index,
            score = search_relevance(query, item)
        }
    end
    table.sort(ranked, function(a, b)
        if a.score ~= b.score then return a.score > b.score end
        return a.index < b.index
    end)
    for index, entry in ipairs(ranked) do results[index] = entry.item end
    return results
end

local function candidate_token(item)
    if item.provider == "knigavuhe" then return "audiobooks-dev-candidate:knigavuhe:" .. tostring(item.bookId) end
    if item.provider == "aknigame" then return "audiobooks-dev-candidate:aknigame:" .. tostring(item.bookId) .. ":" .. tostring(item.slug) end
    return "audiobooks-dev-candidate:aknigi24:" .. tostring(item.slug)
end

local function parse_candidate_token(value)
    value = trim(value)
    local token = value:match("^(audiobooks%-dev%-candidate:.*)$")
        or value:match("^(audiobooks%-candidate:.*)$")
    if not token then return nil end

    local provider, book_id, slug = token:match("^audiobooks%-dev%-candidate:(aknigame):(%d+):([%w%-_]+)$")
    if not provider then
        provider, book_id, slug = token:match("^audiobooks%-candidate:(aknigame):(%d+):([%w%-_]+)$")
    end
    if provider then return provider, book_id, slug end

    provider, book_id = token:match("^audiobooks%-dev%-candidate:(knigavuhe):(%d+)$")
    if not provider then provider, book_id = token:match("^audiobooks%-candidate:(knigavuhe):(%d+)$") end
    if provider then return provider, book_id end

    provider, slug = token:match("^audiobooks%-dev%-candidate:(aknigi24):([%w%-_]+)$")
    if not provider then provider, slug = token:match("^audiobooks%-candidate:(aknigi24):([%w%-_]+)$") end
    if provider then return provider, slug end
    return nil
end

local function fetch_candidate_book(item)
    if not source_enabled(item.provider) then
        return nil, "Источник " .. source_label(item.provider) .. " выключен в настройках плагина."
    end
    if item.provider == "knigavuhe" then
        if type(item.chapters) == "table" then return item end
        return fetch_knig_book_by_id(item.bookId, item.slug)
    end
    if item.provider == "aknigame" then
        if type(item.chapters) == "table" then return item end
        return fetch_aknigame_book_by_id(item.bookId, item.slug)
    end
    return fetch_book(item.slug)
end

local function describe_candidate(item)
    local details = { tostring(item.title or item.slug or "Без названия") }
    if item.author and item.author ~= "" then details[#details + 1] = "автор " .. item.author end
    if item.reader and item.reader ~= "" then details[#details + 1] = "читает " .. item.reader end
    details[#details + 1] = source_label(item.provider)
    return candidate_token(item) .. " — " .. table.concat(details, "; ")
end

local function ask_for_book_title(scope)
    pending_book_followup = {
        stage = "title",
        scope = scope or active_scope(),
        expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
    }
    return "Назовите название, автора или чтеца книги."
end

local function process_pending_book_followup(text, scope)
    local pending = pending_book_followup
    if type(pending) ~= "table" then return nil end
    if jarvis.now() > (tonumber(pending.expires_at) or 0) or pending.scope ~= (scope or active_scope()) then
        pending_book_followup = nil
        return nil
    end

    local query = trim(text)
    local normalized = normalize_text(query):gsub("[%?!%.]+$", "")
    if normalized == "отмена" or normalized == "не надо" or normalized == "забудь" then
        pending_book_followup = nil
        return "Хорошо, поиск книги отменён."
    end

    if pending.stage == "confirm" then
        if normalized == "нет" or normalized == "не включай" or normalized == "другую" then
            pending.stage = "title"
            pending.candidate = nil
            pending.expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
            return "Назовите другую книгу."
        end
        local affirmative = normalized == "да" or normalized == "давай" or normalized == "включай"
            or normalized == "начинай" or normalized == "начнем" or normalized == "начнём"
            or normalized == "конечно" or normalized == "угу" or normalized == "хорошо"
            or normalized:match("^да[%s,]+") ~= nil
        if not affirmative then return "Сказать «да», чтобы начать прослушивание, или назовите другую книгу." end

        local selected = pending.candidate
        local selected_scope = pending.scope
        pending_book_followup = nil
        local book, err = fetch_candidate_book(selected)
        if not book then return err or "Не удалось загрузить найденную книгу." end
        local speaker_scope = selected_scope ~= SHARED_SCOPE and selected_scope or nil
        local message, play_error = start_book(book, true, speaker_scope)
        return message or play_error
    end

    if query == "" then return "Назовите название книги, автора или чтеца." end
    local results, err = search_books(query, { fast = true })
    if not results or #results == 0 then
        pending.expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
        return (err or "Книгу не нашёл.") .. " Назовите название ещё раз или скажите «отмена»."
    end

    local exact = exact_title_matches(query, results)
    local candidate = #exact == 1 and exact[1] or (#exact == 0 and #results == 1 and results[1] or nil)
    if not candidate then
        local matches = #exact > 1 and exact or results
        local lines = { "Нашёл несколько вариантов. Назовите автора или чтеца:" }
        for index = 1, math.min(#matches, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS + MAX_AKNIGAME_RESULTS) do
            lines[#lines + 1] = tostring(index) .. ". " .. describe_candidate(matches[index])
        end
        pending.expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
        return table.concat(lines, "\n")
    end

    pending.stage = "confirm"
    pending.candidate = candidate
    pending.expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
    local description = { "Нашёл «" .. tostring(candidate.title or query) .. "»" }
    if candidate.author and candidate.author ~= "" then description[#description + 1] = "автор " .. candidate.author end
    if candidate.reader and candidate.reader ~= "" then description[#description + 1] = "читает " .. candidate.reader end
    return table.concat(description, ", ") .. ". Сказать «да», чтобы начать прослушивание?"
end

local function confirmation_dialog_text(candidate)
    local details = { "Нашёл «" .. tostring(candidate.title or "аудиокнигу") .. "»" }
    if candidate.author and candidate.author ~= "" then details[#details + 1] = "автор " .. candidate.author end
    if candidate.reader and candidate.reader ~= "" then details[#details + 1] = "читает " .. candidate.reader end
    return table.concat(details, ", ") .. ". Начать прослушивание?"
end

local function schedule_confirmation_dialog(expected_token, attempt)
    local pending = pending_book_followup
    if type(pending) ~= "table" or pending.stage ~= "confirm" or not pending.candidate
        or candidate_token(pending.candidate) ~= expected_token then return end

    local scheduled, timer_id = pcall(jarvis.timers.after, CONFIRM_DIALOG_RETRY_MS, function()
        local current = pending_book_followup
        if type(current) ~= "table" or current.stage ~= "confirm" or not current.candidate
            or candidate_token(current.candidate) ~= expected_token then return end

        local active = false
        if jarvis.dialog and type(jarvis.dialog.active) == "function" then
            local active_ok, active_value = pcall(jarvis.dialog.active)
            active = active_ok and active_value == true
        end
        if active then
            if attempt < MAX_CONFIRM_DIALOG_ATTEMPTS then
                schedule_confirmation_dialog(expected_token, attempt + 1)
            else
                current.confirm_dialog_scheduled = false
                if jarvis.log then pcall(jarvis.log, "Аудиокниги: не удалось открыть диалог подтверждения — активен другой разговор.") end
            end
            return
        end

        local candidate = current.candidate
        local prompt = "Ты продолжаешь подтверждение запуска найденной аудиокниги «" .. tostring(candidate.title or "") .. "». " ..
            "Дождись ответа пользователя. Если он подтверждает любыми словами, включая «да», «давай», «конечно», «начнём» или «начнем», " ..
            "немедленно вызови audiobooks_dev_confirm_play с confirmed=true. Если он отказывается, вызови этот инструмент с confirmed=false. " ..
            "Не задавай вопрос повторно, не ищи книгу ещё раз и не переключайся на музыкальные источники."
        local started, result = pcall(jarvis.dialog.start, confirmation_dialog_text(candidate), prompt)
        if started and type(result) == "table" and result.ok == true then
            current.confirm_dialog_started = true
            return
        end

        local reason = started and type(result) == "table" and tostring(result.reason or "unknown") or tostring(result)
        if reason == "busy" and attempt < MAX_CONFIRM_DIALOG_ATTEMPTS then
            schedule_confirmation_dialog(expected_token, attempt + 1)
            return
        end
        current.confirm_dialog_scheduled = false
        if jarvis.log then pcall(jarvis.log, "Аудиокниги: диалог подтверждения не запустился (" .. reason .. ").") end
    end)
    if scheduled then
        pending.confirm_dialog_scheduled = true
        pending.confirm_dialog_timer_id = timer_id
    else
        pending.confirm_dialog_scheduled = false
        if jarvis.log then pcall(jarvis.log, "Аудиокниги: не удалось запланировать диалог подтверждения.") end
    end
end

local function resolve_book_query(query, options)
    local candidate_provider, candidate_id, candidate_slug = parse_candidate_token(query)
    if candidate_provider then
        if not source_enabled(candidate_provider) then
            return nil, "Источник " .. source_label(candidate_provider) .. " выключен в настройках плагина."
        end
        if candidate_provider == "knigavuhe" then return fetch_knig_book_by_id(candidate_id) end
        if candidate_provider == "aknigame" then return fetch_aknigame_book_by_id(candidate_id, candidate_slug) end
        if candidate_provider == "aknigi24" then return fetch_book(candidate_id) end
        return nil, "Неизвестный источник аудиокниги."
    end

    local results, err = search_books(query, options)
    if not results then return nil, err end
    local preference_results = {}
    for _, item in ipairs(results) do
        if item.provider == "knigavuhe" or item.provider == "aknigame" then preference_results[#preference_results + 1] = item end
    end
    local query_norm = norm_cmd(query)
    local preferred = find_preferred_source_result(preference_results)
    if preferred and query_norm == norm_cmd(preferred.title) then
        return fetch_candidate_book(preferred)
    end

    local exact = {}
    for _, item in ipairs(results) do
        if query_norm == norm_cmd(item.title) then exact[#exact + 1] = item end
    end
    if #exact == 1 then
        return fetch_candidate_book(exact[1])
    end
    if #exact > 1 then
        local lines = { "Нашёл несколько вариантов этой книги. Уточните источник или исполнителя:" }
        for i = 1, math.min(#exact, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS) do
            lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(exact[i])
        end
        return nil, table.concat(lines, "\n")
    end

    if #results == 1 then
        return fetch_candidate_book(results[1])
    end
    local best = pick_best_slug(results, query)
    if best and best.title and norm_cmd(best.title) ~= "" then
        local score = 0
        for _, word in ipairs(query_words(query)) do
            if norm_cmd(best.title .. " " .. tostring(best.author or "") .. " " .. tostring(best.reader or "")):find(word, 1, true) then
                score = score + 1
            end
        end
        if score > 0 then
            local best_score, ties = score, { best }
            for _, item in ipairs(results) do
                if item ~= best then
                    local item_score = 0
                    local candidate_text = norm_cmd(item.title .. " " .. tostring(item.author or "") .. " " .. tostring(item.reader or ""))
                    for _, word in ipairs(query_words(query)) do
                        if candidate_text:find(word, 1, true) then item_score = item_score + 1 end
                    end
                    if item_score == best_score then ties[#ties + 1] = item end
                end
            end
            if #ties == 1 then
                return fetch_candidate_book(best)
            end
        end
    end
    local lines = { "Уточните, какую аудиокнигу включить:" }
    for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS) do
        lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(results[i])
    end
    return nil, table.concat(lines, "\n")
end

local function positions_text(scope)
    scope = scope or active_scope()
    local map = prune_positions(scope)
    local lines = {}
    for id, rec in pairs(map) do
        if type(rec) == "table" then
            local people = rec.author or ""
            if rec.reader and rec.reader ~= "" then
                people = people .. (people ~= "" and "; " or "") .. "читает " .. rec.reader
            end
            local source = source_label(rec.provider or "aknigi24")
            lines[#lines + 1] = tostring(rec.title or id) .. (people ~= "" and (" — " .. people) or "") ..
                " (" .. source .. "): глава " .. tostring(rec.chapter) ..
                ", " .. tostring(math.floor(tonumber(rec.pos) or 0)) .. " с"
        end
    end
    if #lines == 0 then
        return "В сохранённой истории профиля «" .. scope_label(scope) .. "» книг нет."
    end
    table.sort(lines, function(a, b) return norm_cmd(a) < norm_cmd(b) end)
    return "Сохранённые книги профиля «" .. scope_label(scope) .. "» (" .. tostring(#lines) .. "):\n" ..
        table.concat(lines, "\n")
end

local SUPPORT_INFO_TEXT = "🤘 Нравится плагин? Подкинь рыжебородому разрабу на чай и новые идеи! Даже небольшая поддержка помогает развитию проекта!\n\n🧡 Поддержать разработчика на Boosty: https://boosty.to/snr93/donate"

return {
    page_render = function()
        local profile_rows = {}
        local function book_count_label(count)
            local last_two = count % 100
            local last = count % 10
            local noun = "книг"
            if last_two < 11 or last_two > 14 then
                if last == 1 then noun = "книга"
                elseif last >= 2 and last <= 4 then noun = "книги" end
            end
            return tostring(count) .. " " .. noun
        end
        for _, speaker in ipairs(known_speakers()) do
            local positions = prune_positions(speaker.id)
            local count = 0
            for _, record in pairs(positions) do
                if type(record) == "table" and trim(record.title) ~= "" then
                    count = count + 1
                end
            end
            profile_rows[#profile_rows + 1] = scope_label(speaker.id) .. " — " .. book_count_label(count)
        end
        local profile_summary = #profile_rows == 0
            and "Пока нет обнаруженных профилей. Профили появятся после распознавания голоса."
            or table.concat(profile_rows, "\n")
        return {
            fields = {
                support_info = {
                    value = SUPPORT_INFO_TEXT
                },
                profile_summary = {
                    value = profile_summary,
                    hint = "Профили и число книг обновляются автоматически."
                }
            }
        }
    end,

    init = function()
        pcall(jarvis.store.set, LEGACY_COOKIE_KEY, nil)
        prune_positions()
        ensure_watch_timer()
        jarvis.status("Аудиокниги SNR93: готов")
    end,

    on_uninstall = function()
        if watch_timer_id ~= nil and jarvis.timers and jarvis.timers.cancel then
            pcall(jarvis.timers.cancel, watch_timer_id)
            watch_timer_id = nil
        end
        if current_book then stop_current(true) end
        pcall(jarvis.store.set, POSITIONS_KEY, nil)
        pcall(jarvis.store.set, PREFERENCES_KEY, nil)
        local raw_ids = setting(SPEAKER_IDS_KEY)
        local ok, ids = pcall(jarvis.json.decode, raw_ids ~= "" and raw_ids or "[]")
        if ok and type(ids) == "table" then
            for _, value in ipairs(ids) do
                local id = valid_speaker_id(type(value) == "table" and value.id or value)
                if id then
                    pcall(jarvis.store.set, POSITIONS_KEY .. "_user_" .. id, nil)
                    pcall(jarvis.store.set, PREFERENCES_KEY .. "_user_" .. id, nil)
                end
            end
        end
        pcall(jarvis.store.set, SPEAKER_IDS_KEY, nil)
        pcall(jarvis.store.set, LEGACY_COOKIE_KEY, nil)
    end,

    configure = function()
        if current_book and not source_enabled(current_book.provider or "aknigi24") then
            local title = current_book.title
            local provider = current_book.provider or "aknigi24"
            stop_current(true)
            jarvis.status("Источник " .. source_label(provider) .. " выключен. «" .. tostring(title) ..
                "» остановлена, позиция сохранена.")
        end
    end,

    on_event = function(event)
        if type(event) ~= "table" then return end
        local event_type = tostring(event.type or "")
        local source = tostring(event.source or "")
        if event_type == "dialog.ended" then
            local reason = tostring(event.reason or "")
            local pending = pending_book_followup
            if (reason == "idle" or reason == "command") and type(pending) == "table"
                and pending.stage == "confirm" and pending.candidate and not pending.confirm_dialog_started
                and not pending.confirm_dialog_scheduled then
                schedule_confirmation_dialog(candidate_token(pending.candidate), 1)
            end
        end
        if event_type == "dialog.ended"
            or event_type == "dialog.listening" and (source == "word" or source == "слово"
                or source == "кнопка в настройках" or source == "ready") then
            dialog_speaker_id = nil
            active_speaker_id = nil
        end
    end,

    command = function(text, ctx)
        local speaker_id = set_active_speaker(ctx)
        local q = normalize_text(text)
        local saved_books_query = q:gsub("[?!.]+$", "")
        local has_audiobook_term = q:find("аудиокниг", 1, true) ~= nil
        local is_saved_books_query = has_audiobook_term and (
            saved_books_query == "какие аудиокниги я сейчас читаю"
            or saved_books_query == "какие аудиокниги сейчас читаю"
            or saved_books_query == "какие аудиокниги я слушаю"
            or saved_books_query == "какие аудиокниги слушаю"
            or saved_books_query == "список сохранённых аудиокниг"
            or saved_books_query == "список сохраненных аудиокниг"
            or saved_books_query == "покажи сохранённые аудиокниги"
            or saved_books_query == "покажи сохраненные аудиокниги"
        )
        local search_query = q:match("^найди%s+книг[^%s]*%s+(.+)$")
            or q:match("^найди%s+мне%s+книг[^%s]*%s+(.+)$")
            or q:match("^найди%s+аудиокниг[^%s]*%s+(.+)$")
            or q:match("^найди%s+мне%s+аудиокниг[^%s]*%s+(.+)$")
            or q:match("^поиск%s+аудиокниг[^%s]*%s+(.+)$")
        local play_query = q:match("^включи%s+аудиокниг[^%s]*%s+(.+)$")
            or q:match("^включи%s+мне%s+аудиокниг[^%s]*%s+(.+)$")
            or q:match("^слушай%s+аудиокниг[^%s]*%s+(.+)$")
        local asks_for_book_control = current_book ~= nil and current_book.finished ~= true and (
            q == "следующая глава" or q == "следующая" or q == "предыдущая глава" or q == "предыдущая"
            or parse_seek_command(q) ~= nil or q == "пауза" or q == "стоп" or q == "останови"
            or q == "остановить" or q == "продолжить" or q == "продолжи" or q == "играй"
            or q == "где я остановился" or q == "что играет"
        )
        local asks_for_search = q:match("^найди%s+книг[^%s]*$") ~= nil
            or q:match("^найди%s+мне%s+книг[^%s]*$") ~= nil
            or q:match("^найди%s+аудиокниг[^%s]*$") ~= nil
            or q:match("^найди%s+мне%s+аудиокниг[^%s]*$") ~= nil
        local is_audiobook_command = is_saved_books_query or asks_for_search or search_query ~= nil or play_query ~= nil
            or has_audiobook_term or asks_for_book_control

        local is_book_control_phrase = asks_for_book_control or q == "стоп" or q == "останови"
            or q == "остановить" or q == "пауза" or q == "продолжить" or q == "продолжи"
        if pending_book_followup and is_book_control_phrase then
            pending_book_followup = nil
        elseif pending_book_followup then
            local followup = process_pending_book_followup(text, active_scope())
            if followup then return followup end
        end

        if not speaker_id and #known_speakers() > 0 and is_audiobook_command then
            close_active_dialog()
            return "Я не узнал вас по голосу. Попробуйте ещё раз."
        end

        if is_saved_books_query then
            return positions_text()
        end

        if asks_for_search then
            return ask_for_book_title(active_scope())
        end

        local query = search_query
        if query and query ~= "" then
            local results, err = search_books(query, { fast = true })
            if not results then return err end
            local exact = exact_title_matches(query, results)
            if #exact == 1 then
                pending_book_followup = {
                    stage = "confirm",
                    candidate = exact[1],
                    scope = active_scope(),
                    expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
                }
                local candidate = exact[1]
                return "Нашёл «" .. tostring(candidate.title or query) .. "». Сказать «да», чтобы начать прослушивание?"
            end
            local lines = { "Нашёл:" }
            for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS) do
                local item = results[i]
                lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(item)
            end
            return table.concat(lines, "\n")
        end

        if play_query and play_query ~= "" then
            local book, book_err = resolve_book_query(play_query)
            if not book then return book_err end
            local msg, play_err = start_book(book, true)
            return msg or play_err
        end

        if q == "следующая глава" or q == "следующая" then
            local msg, err = next_chapter()
            return msg or err
        end
        if q == "предыдущая глава" or q == "предыдущая" then
            local msg, err = prev_chapter()
            return msg or err
        end
        local seek_delta = parse_seek_command(q)
        if seek_delta and (current_book ~= nil or q:find("книг", 1, true) ~= nil) then
            local msg, err = seek_current(seek_delta, speaker_id ~= nil)
            return msg or err
        end
        if q == "пауза" then
            return pause_current() and "Пауза." or "Аудиокнига не играет."
        end
        if q == "стоп" or q == "останови" or q == "остановить" then
            return stop_current() and "Аудиокнига остановлена." or "Аудиокнига не играет."
        end
        if q == "продолжить" or q == "продолжи" or q == "играй" then
            local msg, err = resume_book()
            return msg or err
        end
        if q == "где я остановился" or q == "что играет" then
            return now_playing_text()
        end
        if q == "останови аудиокнигу" then
            return stop_current() and "Воспроизведение остановлено." or "Аудиокнига не играет."
        end

        return nil
    end,

    panel_action = function(req)
        if type(req) ~= "table" then return { message = "Некорректный запрос." } end
        if req.action == "migrate-shared-history" then
            local speakers = known_speakers()
            local function find_speaker(id)
                id = valid_speaker_id(id)
                if not id then return nil end
                for _, speaker in ipairs(speakers) do
                    if speaker.id == id then return speaker end
                end
                return nil
            end

            if req.step == "confirm-migration" then
                if req.value == "cancel" then return { message = "Перенос отменён. Общая история сохранена." } end
                local target_id = tostring(req.value or ""):match("^migrate:([A-Za-z0-9_%-]+)$")
                local target = find_speaker(target_id)
                if not target then return { message = "Этот голосовой профиль больше не найден. Откройте перенос и выберите профиль заново." } end

                if current_book and book_scope(current_book) == SHARED_SCOPE then
                    local audio, owned = read_audio_state()
                    if owned then save_live_position(audio) end
                end
                local result, err = move_shared_history_to(target.id)
                if not result then return { message = err } end
                if current_book and book_scope(current_book) == SHARED_SCOPE then
                    current_book.speaker_id = target.id
                    current_book.speaker_scope_bound = true
                end
                local name = trim(target.name)
                if name == "" then name = "выбранный профиль" end
                return {
                    message = "Общая история перенесена в профиль «" .. name .. "»: " ..
                        tostring(result.books) .. " записей книг и " .. tostring(result.preferences) ..
                        " предпочтений озвучки. Общая история очищена."
                }
            end

            if req.step == "choose-target" then
                local target = find_speaker(req.value)
                if not target then return { message = "Выберите профиль из списка." } end
                local name = trim(target.name)
                if name == "" then name = "профиль " .. target.id:sub(-6) end
                return {
                    prompt = {
                        step = "confirm-migration",
                        type = "select",
                        label = "Перенести общую историю в «" .. name .. "»?",
                        options = {
                            { value = "cancel", label = "Отмена, оставить общую историю" },
                            { value = "migrate:" .. target.id, label = "Перенести и очистить общую историю" }
                        }
                    }
                }
            end

            if #speakers == 0 then
                return { message = "Пока нет известных голосовых профилей. Пусть нужный пользователь произнесёт любую команду, чтобы плагин распознал его голос, затем откройте перенос снова." }
            end
            local options = {}
            for _, speaker in ipairs(speakers) do
                local name = trim(speaker.name)
                if name == "" then name = "профиль " .. speaker.id:sub(-6) end
                options[#options + 1] = { value = speaker.id, label = name }
            end
            return {
                prompt = {
                    step = "choose-target",
                    type = "select",
                    label = "Выберите профиль для общей истории",
                    options = options
                }
            }
        end

        if req.action == "manage-books-dev" then
            local function sorted_records(scope)
                local positions = prune_positions(scope)
                local records = {}
                for key, record in pairs(positions) do
                    if type(record) == "table" and trim(record.title) ~= "" then
                        records[#records + 1] = { key = tostring(key), record = record }
                    end
                end
                table.sort(records, function(a, b)
                    local title_a = norm_cmd(a.record.title)
                    local title_b = norm_cmd(b.record.title)
                    if title_a == title_b then return a.key < b.key end
                    return title_a < title_b
                end)
                return positions, records
            end

            local function owner_prompt()
                local options = {}
                local function display_name(value)
                    value = trim(value)
                    local length = utf8.len(value)
                    if length and length > 42 then
                        local end_pos = utf8.offset(value, 42)
                        if end_pos then value = value:sub(1, end_pos - 1) .. "…" end
                    end
                    return value
                end
                local function count_label(count)
                    local last_two = count % 100
                    local last = count % 10
                    local noun = "книг"
                    if last_two < 11 or last_two > 14 then
                        if last == 1 then noun = "книга"
                        elseif last >= 2 and last <= 4 then noun = "книги" end
                    end
                    return tostring(count) .. " " .. noun
                end
                local function add_owner(scope, name)
                    local _, records = sorted_records(scope)
                    local count = #records
                    local label = display_name(name) .. " — " .. count_label(count)
                    if #options < 100 then
                        options[#options + 1] = { value = "owner:" .. scope_token(scope), label = label }
                    end
                end
                local shared_positions = prune_positions(SHARED_SCOPE)
                if next(shared_positions) ~= nil then
                    add_owner(SHARED_SCOPE, "Без профиля")
                end
                for _, speaker in ipairs(known_speakers()) do
                    add_owner(speaker.id, scope_label(speaker.id))
                end
                if #options == 0 then return { message = "Профили голосов ещё не распознаны, отслеживаемых книг нет." } end
                return {
                    prompt = {
                        step = "choose-owner",
                        type = "select",
                        label = "Выберите профиль, чьи книги нужно посмотреть",
                        options = options
                    }
                }
            end

            local function book_label(item)
                local record = item.record
                local label = tostring(record.title or item.key)
                local people = trim(record.author)
                if trim(record.reader) ~= "" then
                    people = people .. (people ~= "" and " · " or "") .. "озв. " .. trim(record.reader)
                end
                if people ~= "" then label = label .. " — " .. people end
                local chapter = tonumber(record.chapter)
                local position = math.floor(tonumber(record.pos) or 0)
                if chapter then
                    local time_label
                    if position >= 3600 then
                        time_label = string.format("%d:%02d:%02d", math.floor(position / 3600), math.floor(position / 60) % 60, position % 60)
                    else
                        time_label = string.format("%d:%02d", math.floor(position / 60), position % 60)
                    end
                    label = label .. " — глава " .. tostring(chapter) .. ", " .. time_label
                end
                local length = utf8.len(label)
                if length and length > 160 then
                    local end_pos = utf8.offset(label, 158)
                    if end_pos then label = label:sub(1, end_pos - 1) .. "…" end
                end
                return label
            end

            local function page_prompt(scope, records, first)
                local page_size = 96
                first = math.max(1, math.min(math.floor(tonumber(first) or 1), #records))
                local last = math.min(#records, first + page_size - 1)
                local token = scope_token(scope)
                local options = {}
                for index = first, last do
                    options[#options + 1] = {
                        value = "book:" .. token .. ":" .. records[index].key,
                        label = book_label(records[index])
                    }
                end
                if first > 1 then
                    options[#options + 1] = { value = "__page:" .. token .. ":" .. tostring(math.max(1, first - page_size)), label = "← Предыдущие книги" }
                end
                if last < #records then
                    options[#options + 1] = { value = "__page:" .. token .. ":" .. tostring(last + 1), label = "Следующие книги →" }
                end
                options[#options + 1] = { value = "__back", label = "← К списку профилей" }
                return {
                    prompt = {
                        step = "choose-book",
                        type = "select",
                        label = "Книги профиля «" .. scope_label(scope) .. "»",
                        options = options
                    }
                }
            end

            if req.step == "confirm-delete" then
                if req.value == "cancel" then return { message = "Удаление отменено." } end
                local token, position_key = tostring(req.value or ""):match("^delete:([^:]+):(.+)$")
                if not position_key then return { message = "Не удалось определить книгу для удаления." } end
                local scope = parse_scope_token(token)
                if not scope then return { message = "Не удалось определить профиль владельца книги." } end
                local positions = prune_positions(scope)
                local record = positions[position_key]
                if type(record) ~= "table" then return { message = "Книга уже отсутствует в отслеживаемых." } end
                local title = tostring(record.title or position_key)
                local owner_name = scope_label(scope)
                local was_playing = current_book and book_scope(current_book) == scope
                    and book_position_key(current_book) == position_key or false
                if was_playing then stop_current(true) end
                positions = prune_positions(scope)
                positions[position_key] = nil
                local saved = pcall(jarvis.store.set, storage_key(POSITIONS_KEY, scope), jarvis.json.encode(positions))
                if not saved then return { message = "Не получилось сохранить удаление книги. Попробуйте ещё раз." } end
                forget_preference({
                    provider = record.provider or "aknigi24",
                    bookId = tostring(record.bookId or position_key),
                    speaker_id = scope_user_id(scope),
                    speaker_scope_bound = true
                })
                return {
                    message = "Удалил «" .. title .. "» из профиля «" .. owner_name .. "»." ..
                        (was_playing and " Воспроизведение остановлено." or "")
                }
            end

            if req.step == "choose-owner" then
                local token = tostring(req.value or ""):match("^owner:([^:]+)$")
                local scope = parse_scope_token(token)
                if not scope then return owner_prompt() end
                local _, records = sorted_records(scope)
                if #records == 0 then return { message = "У профиля «" .. scope_label(scope) .. "» пока нет отслеживаемых книг." } end
                return page_prompt(scope, records, 1)
            end

            if req.step == "choose-book" then
                if req.value == "__back" then return owner_prompt() end
                local token, next_page = tostring(req.value or ""):match("^__page:([^:]+):(%d+)$")
                if token then
                    local scope = parse_scope_token(token)
                    local _, records = sorted_records(scope)
                    return page_prompt(scope, records, tonumber(next_page))
                end
                local raw_scope, position_key = tostring(req.value or ""):match("^book:([^:]+):(.+)$")
                local scope = parse_scope_token(raw_scope)
                if not scope or not position_key then return { message = "Не удалось определить профиль или книгу." } end
                local positions = prune_positions(scope)
                local record = positions[position_key]
                if type(record) ~= "table" then return { message = "Книга уже отсутствует в отслеживаемых." } end
                return {
                    prompt = {
                        step = "confirm-delete",
                        type = "select",
                        label = "Удалить «" .. tostring(record.title or position_key) .. "» у профиля «" .. scope_label(scope) .. "»?",
                        options = {
                            { value = "cancel", label = "Оставить книгу" },
                            { value = "delete:" .. scope_token(scope) .. ":" .. position_key, label = "Удалить эту книгу у этого профиля" }
                        }
                    }
                }
            end
            return owner_prompt()
        end
        if req.action == "clear_positions" then
            pcall(jarvis.store.set, storage_key(POSITIONS_KEY, active_scope()), "{}")
            return { message = "Сохранённые позиции очищены." }
        end
        if req.action == "show_positions" then
            return { message = positions_text() }
        end
        if req.action == "connect" then
            return { message = "Плагин не требует входа. Скажите: «найди аудиокнигу ...»." }
        end
        return { message = "Готово." }
    end,

    tools = {
        {
            name = "audiobooks_dev_confirm_play",
            description = "Use only inside the audiobook plugin's dedicated confirmation dialog after it has already found one exact book and asked whether to start playback. Call with confirmed=true for any clear affirmative, including да, давай, конечно, начнём, or начнем; call with confirmed=false for refusal. Never search for another book here.",
            parameters = {
                type = "object",
                properties = {
                    confirmed = { type = "boolean", description = "Whether the user agreed to start the already selected audiobook." }
                },
                required = { "confirmed" }
            },
            handler = function(args, ctx)
                local pending = pending_book_followup
                local scope
                if type(ctx) == "table" and type(ctx.speaker) == "table" then
                    scope = profile_scope_for_tool(args, ctx)
                elseif type(pending) == "table" and pending.confirm_dialog_started then
                    -- Диалог создан плагином для уже проверенного владельца книги.
                    scope = pending.scope
                else
                    scope = profile_scope_for_tool(args, ctx)
                end
                if not scope then return "Я не узнал вас по голосу. Попробуйте ещё раз." end
                if type(pending) ~= "table" or pending.stage ~= "confirm" or pending.scope ~= scope then
                    return "Подтверждение книги уже истекло. Назовите её ещё раз, и я выполню поиск."
                end
                if type(args) ~= "table" or args.confirmed ~= true then
                    pending_book_followup = nil
                    if jarvis.dialog and type(jarvis.dialog.close) == "function" then pcall(jarvis.dialog.close) end
                    return "Хорошо, не запускаю книгу."
                end
                local message = process_pending_book_followup("да", scope)
                if jarvis.dialog and type(jarvis.dialog.close) == "function" then pcall(jarvis.dialog.close) end
                return message or "Не удалось подтвердить запуск книги. Назовите её ещё раз."
            end
        },
        {
            name = "audiobooks_dev_search",
            description = "Use this tool when the user's intent is clearly to find or listen to a BOOK, even when they do not say аудиокнига. Examples: find or play a named book, novel, or story; ask for a book by author or narrator; continue the current book; or resume its chapter. The query must contain a title, author, narrator, or other identifying detail; for a generic request, ask what book they want. Never use this tool for a song, track, artist, album, genre, playlist, or an actual bus trip. Search Aknigi24, Knigavuhe, and Akniga.me and return the results during this tool call. Do not tell the user to repeat a pending search. After giving one unambiguous book result, ask whether to start it. If the user answers Да, Да, давай, Конечно, Начнём, Начнем, or another clear affirmative to that question, treat it as permission and immediately call core play_music with source audiobooks-snr93 and the exact candidate ID from the latest search. Do not ask again, search again, or switch to another music source. A search alone is not permission to start playback. Results include source, author, and narrator where available. If multiple narrator variants are found, ask which narrator the user prefers before asking to start playback. If play_music reports startup is still being checked, call audiobooks_dev_playback_status until it confirms playback or reports failure. Do not retry play_music while startup is pending. The chosen narrator is remembered for future requests. Use core music_control command=next/prev for chapter navigation.",
            parameters = {
                type = "object",
                properties = {
                    query = { type = "string", description = "Название или другие данные для поиска книги; слово «аудиокнига» не требуется. Например: «Последний автобус до села Глубокое»" }
                },
                required = { "query" }
            },
            handler = function(args, ctx)
                local query = type(args) == "table" and tostring(args.query or "") or ""
                if query == "" then return "Укажите название." end
                local normalized_query = normalize_text(query):gsub("[%?!%.]+$", "")
                local generic_queries = {
                    ["книга"] = true, ["книгу"] = true, ["книги"] = true,
                    ["аудиокнига"] = true, ["аудиокнигу"] = true, ["аудиокниги"] = true,
                    ["аудиокнигой"] = true, ["аудиокниге"] = true, ["аудиокниг"] = true,
                    ["найди книгу"] = true, ["найди мне книгу"] = true,
                    ["найди аудиокнигу"] = true, ["найди мне аудиокнигу"] = true,
                    ["хочу книгу"] = true, ["хочу аудиокнигу"] = true,
                    ["что-нибудь послушать"] = true, ["что нибудь послушать"] = true,
                    ["любую книгу"] = true, ["любую аудиокнигу"] = true
                }
                local scope = profile_scope_for_tool(args, ctx)
                if not scope then return "Я не узнал вас по голосу. Попробуйте ещё раз." end
                if generic_queries[normalized_query] then
                    return ask_for_book_title(scope)
                end
                local results, err = search_books(query, { fast = true })
                if not results then return err end
                local exact = exact_title_matches(query, results)
                if #exact == 1 then
                    pending_book_followup = {
                        stage = "confirm",
                        candidate = exact[1],
                        scope = scope,
                        expires_at = jarvis.now() + BOOK_FOLLOWUP_TTL_MS
                    }
                else
                    pending_book_followup = nil
                end
                local lines = { "Нашёл:" }
                for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS + MAX_AKNIGAME_RESULTS) do
                    local item = results[i]
                    lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(item)
                end
                return table.concat(lines, "\n")
            end
        },
        {
            name = "audiobooks_dev_playback_status",
            description = "Check whether the most recent audiobook start or voice-requested seek was confirmed by the player. After play_music or music_control returns the plugin message that playback is still being checked, call this tool. If it says the player is still buffering, wait briefly and call again; do not repeat the playback or seek command. Tell the user playback started or the seek completed only after this tool returns confirmation. The core supplies the recognized speaker context; do not infer a profile from conversation history.",
            parameters = {
                type = "object",
                properties = {}
            },
            handler = function(args, ctx)
                local scope = profile_scope_for_tool(args, ctx)
                if not scope then return "Я не узнал вас по голосу. Попробуйте ещё раз." end
                return pending_playback_status(scope)
            end
        },
        {
            name = "audiobooks_dev_saved_books",
            description = "Use only when the user's latest request explicitly says аудиокнига in any Russian case and asks which audiobooks are saved or in progress. Never use for generic requests about books, songs, artists, genres, playlists, or music. The core supplies the recognized speaker context; do not infer a profile from conversation history. Use only records returned by this tool.",
            parameters = {
                type = "object",
                properties = {}
            },
            handler = function(args, ctx)
                local scope = profile_scope_for_tool(args, ctx)
                if not scope then return "Я не узнал вас по голосу. Попробуйте ещё раз." end
                return positions_text(scope)
            end
        },
        {
            name = "audiobooks_dev_now_playing",
            description = "Use only when the user's latest request explicitly says аудиокнига in any Russian case and asks which audiobook is playing. Never use for a general music now-playing request. The core supplies the recognized speaker context; do not infer a profile from conversation history. For saved reading history, call audiobooks_dev_saved_books.",
            parameters = {
                type = "object",
                properties = {}
            },
            handler = function(args, ctx)
                local scope = profile_scope_for_tool(args, ctx)
                if not scope then return "Я не узнал вас по голосу. Попробуйте ещё раз." end
                return now_playing_text(scope)
            end
        },

    },

    music = function(req)
        req = type(req) == "table" and req or {}
        local op = tostring(req.op or "state")
        local args = type(req.args) == "table" and req.args or {}
        local speaker_id

        if type(args.speaker) == "table" then
            speaker_id = set_active_speaker({ speaker = args.speaker })
            if speaker_id then dialog_speaker_id = speaker_id end
        elseif current_book and (op == "pause" or op == "resume" or op == "stop" or op == "seek" or op == "next" or op == "prev") then
            -- Кнопки плеера могут прийти без голоса; для них сохраняем владельца текущей книги.
            active_speaker_id = scope_user_id(book_scope(current_book))
        else
            -- Продолжающий вызов в том же диалоге использует профиль, подтверждённый предыдущим инструментом.
            active_speaker_id = valid_speaker_id(dialog_speaker_id) and dialog_speaker_id or nil
        end

        local function state()
            local audio, owned = read_audio_state()
            local total = current_book and chapter_count(current_book) or 0
            local chapter_label = current_book and ("Глава " .. tostring(current_book.chapter) .. " из " .. tostring(total)) or ""
            local author_label = chapter_label
            local track_id = current_book and ("audiobooks-dev-candidate:aknigi24:" .. tostring(current_book.slug or current_book.bookId)) or ""
            if current_book and current_book.provider == "knigavuhe" then
                track_id = "audiobooks-dev-candidate:knigavuhe:" .. tostring(current_book.bookId)
                author_label = tostring(current_book.author or "")
                if current_book.reader and current_book.reader ~= "" then
                    author_label = author_label .. (author_label ~= "" and " · " or "") .. "читает " .. current_book.reader
                end
                local part_title = chapter_title(current_book, current_book.chapter)
                author_label = author_label .. (author_label ~= "" and " · " or "") .. part_title
            elseif current_book and current_book.provider == "aknigame" then
                track_id = "audiobooks-dev-candidate:aknigame:" .. tostring(current_book.bookId) .. ":" .. tostring(current_book.slug)
                author_label = tostring(current_book.author or "")
                if current_book.reader and current_book.reader ~= "" then
                    author_label = author_label .. (author_label ~= "" and " · " or "") .. "читает " .. current_book.reader
                end
                author_label = author_label .. (author_label ~= "" and " · " or "") .. chapter_title(current_book, current_book.chapter)
            end
            local track = {
                ID = track_id,
                Title = current_book and current_book.title or "",
                Author = author_label,
                Album = "Аудиокнига",
                Duration = current_book and (chapter_duration(current_book, current_book.chapter) or 0) or 0,
                Art = current_book and current_book.cover or "",
                Thumb = current_book and current_book.cover or "",
                Url = current_book and current_book.url or "",
                Chapter = current_book and current_book.chapter or 0
            }
            local next_items = current_book and not current_book.finished and chapter_queue(current_book) or empty_array()
            return {
                source = "audiobooks-snr93",
                source_name = "Аудиокниги SNR93 (dev)",
                active = current_book ~= nil,
                playing = owned and not current_book.finished and audio.playing == true or false,
                paused = current_book ~= nil and is_paused,
                ended = current_book ~= nil and (current_book.finished == true or (owned and audio.ended == true)) or false,
                can_next = current_book ~= nil and not current_book.finished and adjacent_chapter(current_book, current_book.chapter, 1) ~= nil or false,
                track = track,
                cur = track,
                pos = owned and (tonumber(audio.pos) or 0) or (current_book and current_book.pos or 0),
                dur = owned and (tonumber(audio.dur) or track.Duration) or track.Duration,
                next = next_items,
                queue = #next_items,
                wave = false,
                ["repeat"] = false,
                shuffle = false,
                error = owned and tostring(audio.error or "") or ""
            }
        end

        local function tracked_status(record)
            local chapter = tonumber(record and record.chapter)
            local position = math.floor(tonumber(record and record.pos) or 0)
            if not chapter or position <= 0 then return "" end
            local time_label
            if position >= 3600 then
                time_label = string.format("%d:%02d:%02d", math.floor(position / 3600), math.floor(position / 60) % 60, position % 60)
            else
                time_label = string.format("%d:%02d", math.floor(position / 60), position % 60)
            end
            return "Остановились на главе " .. tostring(chapter) .. ", " .. time_label
        end

        local raw_play_query = trim(args.query or args.id or "")
        if op == "play" and raw_play_query == "" then
            return {
                error = "Укажите название аудиокниги или candidate ID из результата поиска.",
                state = state()
            }
        end
        if op == "play" and not speaker_id and #known_speakers() > 0 then
            close_active_dialog()
            return {
                error = "Я не узнал вас по голосу. Попробуйте ещё раз.",
                state = state()
            }
        end

        local function book_items_for_scope(scope)
            local positions = prune_positions(scope)
            local books = {}
            for key, record in pairs(positions) do
                if type(record) == "table" and trim(record.title) ~= "" then
                    local provider = record.provider or tostring(key):match("^(%a+):") or "aknigi24"
                    if source_enabled(provider) then
                        local book_id = tostring(record.bookId or tostring(key):gsub("^%a+:", ""))
                        local cover_base = provider == "knigavuhe" and KNIG_BASE or (provider == "aknigame" and AKNIGAME_BASE or BASE)
                        local cover = normalize_cover_url(record.cover, cover_base)
                        local author = trim(record.author)
                        if trim(record.reader) ~= "" then
                            author = author .. (author ~= "" and " · " or "") .. "озв. " .. trim(record.reader)
                        end
                        local progress = tracked_status(record)
                        if progress ~= "" then author = author .. (author ~= "" and " · " or "") .. progress end
                        books[#books + 1] = {
                            ID = "audiobooks-dev-book:" .. scope_token(scope) .. ":" .. provider .. ":" .. book_id,
                            Title = tostring(record.title),
                            Author = author,
                            kind = "track",
                            Art = cover,
                            Thumb = cover,
                            Count = tonumber(record.chapterCount) or 0,
                            source = "audiobooks-snr93"
                        }
                    end
                end
            end
            table.sort(books, function(a, b) return norm_cmd(a.Title) < norm_cmd(b.Title) end)
            return books
        end

        if op == "state" or op == "snapshot" then
            local snapshot = state()
            return { state = snapshot, value = snapshot }
        end

        if op == "next" then
            local msg, err = next_chapter()
            if err then return { error = err, state = state() } end
            return { value = msg, state = state() }
        end

        if op == "prev" then
            local msg, err = prev_chapter()
            if err then return { error = err, state = state() } end
            return { value = msg, state = state() }
        end

        if op == "pause" then
            if not pause_current() then return { error = "Аудиокнига не играет.", state = state() } end
            return { state = state(), value = true }
        end

        if op == "resume" then
            local msg, err = resume_book()
            if err then return { error = err, state = state() } end
            return { state = state(), value = msg }
        end

        if op == "stop" then
            if not stop_current() then return { error = "Для этого пользователя аудиокнига не играет.", state = state() } end
            return { state = state(), value = true }
        end

        if op == "seek" then
            if not current_book_matches_active_speaker() then return { error = "Для этого пользователя аудиокнига не играет.", state = state() } end
            local audio, owned = read_audio_state()
            if not current_book then return { error = "Аудиокнига больше не активна.", state = state() } end
            local delta = tonumber(args.delta)
            local is_abs = args.abs == true
            if delta ~= nil and not is_abs then
                if math.abs(delta) > 100000 then delta = delta / 1000 end
                local msg, err = seek_current(delta, speaker_id ~= nil)
                if err then return { error = err, state = state() } end
                return { state = state(), value = msg }
            end
            local target_sec = delta
            if target_sec == nil then
                target_sec = tonumber(args.position) or tonumber(req.position)
            end
            if target_sec == nil then return { error = "Не указана позиция для перемотки.", state = state() } end
            if target_sec > 100000 then target_sec = target_sec / 1000 end
            local dur = chapter_duration(current_book, current_book.chapter) or 0
            target_sec = math.max(0, target_sec)
            if dur > 0 then target_sec = math.min(target_sec, math.max(0, dur - 1)) end
            if is_paused then
                current_book.pos = target_sec
                current_book.finished = false
                set_position(current_book, current_book.chapter, target_sec)
                return { state = state(), value = true }
            end
            local msg, err = play_chapter(current_book, current_book.chapter, target_sec, false, false, speaker_id ~= nil)
            if err then return { error = err, state = state() } end
            current_book.pos = target_sec
            return { state = state(), value = msg }
        end

        if op == "search" then
            local query = trim(args.query or args.q or "")
            if query == "" then
                return { value = { items = empty_array(), tracks = empty_array() }, state = state() }
            end
            if not normalize_text(query):find("аудиокниг", 1, true) then
                return { error = "Для поиска аудиокниг запрос должен содержать слово «аудиокнига» в любой форме.", state = state() }
            end
            local results, search_error = search_books(query)
            if not results then return { error = search_error or "Ничего не найдено.", state = state() } end
            sort_search_results(query, results)

            local items = {}
            local aknigi_count = 0
            local knig_count = 0
            local aknigame_count = 0
            for _, result in ipairs(results) do
                local book
                if result.provider == "knigavuhe" then
                    if knig_count < MAX_KNIG_RESULTS then
                        knig_count = knig_count + 1
                        book = result
                    end
                elseif result.provider == "aknigame" then
                    if aknigame_count < MAX_AKNIGAME_RESULTS then
                        aknigame_count = aknigame_count + 1
                        book = result
                    end
                elseif aknigi_count < MAX_SEARCH_RESULTS then
                    aknigi_count = aknigi_count + 1
                    book = fetch_book(result.slug)
                end

                if book then
                    local people = trim(book.author)
                    if trim(book.reader) ~= "" then
                        people = people .. (people ~= "" and " · " or "") .. "читает " .. trim(book.reader)
                    end
                    local duration = 0
                    for _, chapter_id in ipairs(chapter_ids(book)) do
                        duration = duration + (chapter_duration(book, chapter_id) or 0)
                    end
                    if duration <= 0 and tonumber(book.duration) then duration = tonumber(book.duration) end
                    local provider = book.provider or "aknigi24"
                    local source_name = source_label(provider)
                    local cover_base = provider == "knigavuhe" and KNIG_BASE or (provider == "aknigame" and AKNIGAME_BASE or BASE)
                    local book_id = provider == "aknigame"
                        and ("audiobooks-dev-candidate:aknigame:" .. tostring(book.bookId) .. ":" .. tostring(book.slug))
                        or (provider == "knigavuhe"
                            and ("audiobooks-dev-candidate:knigavuhe:" .. tostring(book.bookId))
                            or ("audiobooks-dev-candidate:aknigi24:" .. tostring(book.slug or book.bookId)))
                    items[#items + 1] = {
                        ID = book_id,
                        Title = tostring(book.title or result.title or "Без названия"),
                        Author = people,
                        Album = source_name,
                        Duration = duration,
                        Art = normalize_cover_url(book.cover, cover_base),
                        Thumb = normalize_cover_url(book.cover, cover_base),
                        Url = tostring(book.url or ""),
                        kind = "track",
                        source = "audiobooks-snr93"
                    }
                end
            end
            if #items == 0 then
                return { error = "Не удалось загрузить найденные книги.", state = state() }
            end
            return { value = { items = items, tracks = items, query = query }, state = state() }
        end

        if op == "play_id" then
            local id = tostring(args.id or "")
            local book_scope_token, book_provider, book_id = id:match("^audiobooks%-dev%-book:([^:]+):([^:]+):(%d+)$")
            if book_scope_token then
                local scope = parse_scope_token(book_scope_token)
                if not scope or (book_provider ~= "aknigi24" and book_provider ~= "knigavuhe" and book_provider ~= "aknigame") then
                    return { error = "Книга в плейлисте профиля больше недоступна.", state = state() }
                end
                if not source_enabled(book_provider) then
                    return { error = "Источник " .. source_label(book_provider) .. " выключен в настройках плагина.", state = state() }
                end
                local record = prune_positions(scope)[position_key_for(book_provider, book_id)]
                if type(record) ~= "table" then return { error = "Книга больше не сохранена в этом профиле.", state = state() } end
                local book, fetch_err = fetch_fresh_book(record)
                if not book then return { error = fetch_err or "Не удалось загрузить книгу.", state = state() } end
                book.speaker_id = scope_user_id(scope)
                book.speaker_scope_bound = true
                local msg, err = start_book(book, true, scope)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            local scope_token_value, scoped_provider, scoped_book_id, scoped_chapter = id:match("^audiobooks%-dev%-chapter:([^:]+):([^:]+):(%d+):(%d+)$")
            if scope_token_value then
                local scope = parse_scope_token(scope_token_value)
                if not scope then return { error = "Голосовой профиль больше не найден.", state = state() } end
                if not source_enabled(scoped_provider) then
                    return { error = "Источник " .. source_label(scoped_provider) .. " выключен в настройках плагина.", state = state() }
                end
                local positions = prune_positions(scope)
                local record = positions[position_key_for(scoped_provider, scoped_book_id)]
                if type(record) ~= "table" then return { error = "Книга больше не сохранена в этом профиле.", state = state() } end
                local book, fetch_err = fetch_fresh_book(record)
                if not book then return { error = fetch_err or "Не удалось загрузить книгу.", state = state() } end
                book.speaker_id = scope_user_id(scope)
                book.speaker_scope_bound = true
                local chapter = tonumber(scoped_chapter)
                if not has_chapter(book, chapter) then return { error = "Глава книги больше недоступна.", state = state() } end
                local msg, err = play_chapter(book, chapter, 0)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            local chapter_provider, chapter_book_id, chapter_num = id:match("^audiobooks%-dev%-chapter:([^:]+):(%d+):(%d+)$")
            if chapter_provider then
                if not source_enabled(chapter_provider) then
                    return { error = "Источник " .. source_label(chapter_provider) .. " выключен в настройках плагина.", state = state() }
                end
                local book = current_book
                if not book or book.provider ~= chapter_provider or tostring(book.bookId) ~= chapter_book_id then
                    local fetch_err
                    if chapter_provider == "aknigi24" then
                        book, fetch_err = fetch_book_by_id(chapter_book_id)
                    elseif chapter_provider == "knigavuhe" then
                        book, fetch_err = fetch_knig_book_by_id(chapter_book_id)
                    elseif chapter_provider == "aknigame" then
                        book, fetch_err = fetch_aknigame_book_by_id(chapter_book_id)
                    else
                        return { error = "Неизвестный источник аудиокниги.", state = state() }
                    end
                    if not book then return { error = fetch_err or "Книга больше недоступна.", state = state() } end
                end
                chapter_num = tonumber(chapter_num)
                if not has_chapter(book, chapter_num) then
                    return { error = "Глава книги больше недоступна.", state = state() }
                end
                book.speaker_id = active_speaker_id
                book.speaker_scope_bound = true
                local msg, err = play_chapter(book, chapter_num, 0)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end

            local candidate_provider, candidate_book_id, candidate_slug =
                id:match("^audiobooks%-dev%-candidate:(aknigame):(%d+):([%w%-_]+)$")
            if not candidate_provider then
                candidate_provider, candidate_book_id = id:match("^audiobooks%-dev%-candidate:(knigavuhe):(%d+)$")
            end
            if not candidate_provider then
                candidate_provider, candidate_book_id = id:match("^audiobooks%-dev%-candidate:(aknigi24):([%w%-]+)$")
            end
            if candidate_provider then
                if not source_enabled(candidate_provider) then
                    return { error = "Источник " .. source_label(candidate_provider) .. " выключен в настройках плагина.", state = state() }
                end
                local book, fetch_err
                if candidate_provider == "aknigi24" then
                    book, fetch_err = fetch_book(candidate_book_id)
                elseif candidate_provider == "knigavuhe" then
                    book, fetch_err = fetch_knig_book_by_id(candidate_book_id)
                elseif candidate_provider == "aknigame" then
                    book, fetch_err = fetch_aknigame_book_by_id(candidate_book_id, candidate_slug)
                else
                    return { error = "Неизвестный источник аудиокниги.", state = state() }
                end
                if not book then return { error = fetch_err or "Книга больше недоступна.", state = state() } end
                if type(pending_book_followup) == "table" and pending_book_followup.stage == "confirm"
                    and candidate_token(pending_book_followup.candidate) == id then
                    pending_book_followup = nil
                end
                local msg, play_err = start_book(book, true)
                if play_err then return { error = play_err, state = state() } end
                return { value = msg, state = state() }
            end
            return { error = "ID дорожки не принадлежит dev-версии плагина аудиокниг.", state = state() }
        end
        if op == "play" then
            local query = tostring(args.query or args.id or "")
            local confirmation = normalize_text(query):gsub("[%?!%.]+$", "")
            local affirmative = confirmation == "да" or confirmation == "давай" or confirmation == "включай"
                or confirmation == "начинай" or confirmation == "начнем" or confirmation == "начнём"
                or confirmation == "конечно" or confirmation == "угу" or confirmation == "хорошо"
                or confirmation:match("^да[%s,]+") ~= nil
            if affirmative and type(pending_book_followup) == "table" and pending_book_followup.stage == "confirm" then
                local message = process_pending_book_followup(query, active_scope())
                if message then return { value = message, state = state() } end
            end
            if query == "" or args.autoplay == true or query == "продолжи" or query == "продолжить" then
                local msg, err = resume_book()
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            local book, book_err = resolve_book_query(query, { fast = true })
            if not book then return { value = book_err or "Ничего не найдено.", state = state() } end
            local msg, play_err = start_book(book, true)
            if play_err then return { error = play_err, state = state() } end
            return { value = msg, state = state() }
        end

        if op == "play_playlist" then
            local playlist_id = tostring(args.id or "")
            local token, provider, book_id = playlist_id:match("^audiobooks%-dev%-book:([^:]+):([^:]+):(%d+)$")
            local scope = token and parse_scope_token(token) or nil
            local records = {}
            if token then
                if not scope or (provider ~= "aknigi24" and provider ~= "knigavuhe" and provider ~= "aknigame") then
                    return { error = "Плейлист книги больше недоступен.", state = state() }
                end
                local record = prune_positions(scope)[position_key_for(provider, book_id)]
                if type(record) == "table" and source_enabled(provider) then records[1] = record end
            else
                provider, book_id = playlist_id:match("^audiobooks-dev-tracked:([^:]+):(%d+)$")
                if provider == "aknigi24" or provider == "knigavuhe" or provider == "aknigame" then
                    scope = active_scope()
                    local record = prune_positions(scope)[position_key_for(provider, book_id)]
                    if type(record) == "table" and source_enabled(provider) then records[1] = record end
                end
            end
            if not token and #records == 0 then
                token = playlist_id:match("^audiobooks%-dev%-profile:([^:]+)$")
                scope = parse_scope_token(token)
                if not scope then return { error = "Плейлист профиля больше недоступен.", state = state() } end
                local positions = prune_positions(scope)
                for key, record in pairs(positions) do
                    local record_provider = type(record) == "table" and (record.provider or tostring(key):match("^(%a+):")) or nil
                    if record_provider and type(record) == "table" and source_enabled(record_provider) then
                        records[#records + 1] = record
                    end
                end
                table.sort(records, function(a, b) return norm_cmd(a.title) < norm_cmd(b.title) end)
            end
            if #records == 0 then return { error = "В этом профиле нет книг, доступных для воспроизведения.", state = state() } end
            if args.shuffle == true and #records > 1 then
                for index = #records, 2, -1 do
                    local other = math.random(index)
                    records[index], records[other] = records[other], records[index]
                end
            end
            local index = math.floor(tonumber(args.index) or 0) + 1
            if args.shuffle == true or token and provider ~= nil then index = 1 end
            index = math.max(1, math.min(index, #records))
            audiobook_playlist_queue = { scope = scope, records = records, index = index }
            local book, fetch_err = fetch_fresh_book(records[index])
            if not book then
                audiobook_playlist_queue = nil
                return { error = fetch_err or "Не удалось загрузить книгу из плейлиста.", state = state() }
            end
            book.speaker_id = scope_user_id(scope)
            book.speaker_scope_bound = true
            local msg, play_err = start_book(book, true, scope, true)
            if play_err then
                if not is_playback_pending_error(play_err) then audiobook_playlist_queue = nil end
                return { error = play_err, state = state() }
            end
            return { value = msg, state = state() }
        end

        if op == "library" then
            local playlists = {}
            for _, speaker in ipairs(known_speakers()) do
                local books = book_items_for_scope(speaker.id)
                playlists[#playlists + 1] = {
                    ID = "audiobooks-dev-profile:" .. speaker.id,
                    Title = scope_label(speaker.id),
                    Author = tostring(#books) .. " книг",
                    kind = "playlist",
                    Count = #books,
                    source = "audiobooks-snr93"
                }
            end
            local shared_positions = prune_positions(SHARED_SCOPE)
            if next(shared_positions) ~= nil then
                local books = book_items_for_scope(SHARED_SCOPE)
                playlists[#playlists + 1] = {
                    ID = "audiobooks-dev-profile:shared",
                    Title = "Без профиля",
                    Author = tostring(#books) .. " книг",
                    kind = "playlist",
                    Count = #books,
                    source = "audiobooks-snr93"
                }
            end
            return {
                value = {
                    liked = false,
                    playlists = playlists,
                    items = playlists,
                    sections = empty_array(),
                    albums = empty_array(),
                    artists = empty_array()
                },
                state = state()
            }
        end

        if op == "playlist_items" or op == "playlist_tracks" then
            local playlist_id = tostring(args.id or args.playlist_id or "")
            local profile_token = playlist_id:match("^audiobooks%-dev%-profile:([^:]+)$")
            if profile_token then
                local scope = parse_scope_token(profile_token)
                if not scope then return { error = "Голосовой профиль больше не найден.", state = state() } end
                local books = book_items_for_scope(scope)
                return { value = { items = books, tracks = books, title = scope_label(scope) }, state = state() }
            end

            local token, provider, book_id = playlist_id:match("^audiobooks%-dev%-book:([^:]+):([^:]+):(%d+)$")
            local scope = token and parse_scope_token(token) or nil
            if not token then
                provider, book_id = playlist_id:match("^audiobooks-dev-tracked:([^:]+):(%d+)$")
                if provider == "aknigi24" or provider == "knigavuhe" or provider == "aknigame" then
                    scope = active_scope()
                end
            end
            if not scope or (provider ~= "aknigi24" and provider ~= "knigavuhe" and provider ~= "aknigame") then
                return { error = "Книга не найдена в списке профиля.", state = state() }
            end
            local positions = prune_positions(scope)
            local position_key = position_key_for(provider, book_id)
            local record = positions[position_key]
            if type(record) ~= "table" then return { error = "Книга больше не сохранена в плейлистах.", state = state() } end
            local book, fetch_error = fetch_fresh_book(record)
            if not book then return { error = fetch_error or "Не удалось загрузить главы книги.", state = state() } end
            book.speaker_id = scope_user_id(scope)
            book.speaker_scope_bound = true
            set_position(book, record.chapter, record.pos)
            positions = prune_positions(scope)
            record = positions[position_key] or record

            local completed = {}
            if type(record.completedChapters) == "table" then
                for _, id in ipairs(record.completedChapters) do completed[tonumber(id)] = true end
            end
            local chapters = {}
            for _, chapter_id in ipairs(chapter_ids(book)) do
                local title = chapter_title(book, chapter_id)
                if completed[chapter_id] then
                    title = title .. " (прослушана)"
                elseif tonumber(record.chapter) == chapter_id and (tonumber(record.pos) or 0) > 0 then
                    title = title .. " (" .. tracked_status(record) .. ")"
                end
                local track_id = "audiobooks-dev-chapter:" .. scope_token(scope) .. ":" .. provider .. ":" .. book_id .. ":" .. tostring(chapter_id)
                local author = tostring(book.author or "")
                if trim(book.reader) ~= "" then author = author .. (author ~= "" and " · " or "") .. "озв. " .. trim(book.reader) end
                chapters[#chapters + 1] = {
                    ID = track_id, Title = title, Author = author, Album = tostring(book.title or record.title),
                    Duration = chapter_duration(book, chapter_id) or 0,
                    Art = tostring(book.cover or record.cover or ""), Thumb = tostring(book.cover or record.cover or ""),
                    Url = tostring(book.url or ""), source = "audiobooks-snr93", kind = "track", Kind = "track"
                }
            end
            return { value = { items = chapters, tracks = chapters, title = tostring(book.title or record.title) }, state = state() }
        end


        return { error = "Операция не поддерживается: " .. op, state = state() }
    end
}

