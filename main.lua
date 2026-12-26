-- Generated from src modules by build.ps1.
-- AudioBooks SNR93: аудиокниги с Aknigi24
local BASE = "https://aknigi24.com"
local KNIG_BASE = "https://knigavuhe.org"
local POSITIONS_KEY = "audiobooks_positions"
local PREFERENCES_KEY = "audiobooks_preferences"
local LEGACY_COOKIE_KEY = "aknigi24_cookie"
local TTL_DAYS = 90
local TTL_SEC = TTL_DAYS * 86400
local MAX_SEARCH_RESULTS = 5
local MAX_KNIG_RESULTS = 10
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
    if type(book) == "table" and book.provider == "knigavuhe" then
        return "knigavuhe:" .. tostring(book_id)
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
    map[book_position_key(book)] = {
        provider = book.provider or "aknigi24",
        title = book.title or "",
        author = book.author or "",
        reader = book.reader or "",
        bookId = tostring(book.bookId),
        slug = book.slug or "",
        url = book.url or "",
        chapter = tonumber(chapter) or 1,
        pos = math.max(0, math.floor(tonumber(pos) or 0)),
        updated = math.floor(jarvis.now() / 1000)
    }
    save_positions(map)
end
local function clear_position(book)
    local map = prune_positions()
    map[book_position_key(book)] = nil
    save_positions(map)
end

local function preference_key(book)
    return "knigavuhe|" .. norm_cmd(book.title) .. "|" .. norm_cmd(book.author)
end

local function remember_preference(book)
    if type(book) ~= "table" or book.provider ~= "knigavuhe" then return end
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

-- ===== HTTP =====

local function fetch_site(base, path)
    local url = path:match("^https?://") and path or (base .. path)
    local headers = {
        ["Accept"] = "text/html,application/xhtml+xml,application/json",
        ["Accept-Language"] = "ru-RU,ru;q=0.9",
        ["User-Agent"] = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/133.0.0.0 Safari/537.36"
    }
    local ok, resp = pcall(jarvis.fetch, url, {
        method = "GET",
        timeout_ms = 12000,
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

local function fetch_page(path)
    return fetch_site(BASE, path)
end

local function fetch_knig_page(path)
    return fetch_site(KNIG_BASE, path)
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

local function fetch_search(query)
    local html, err = fetch_page("/search?q=" .. jarvis.urlencode(query))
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
    local author = description:match("[Аа]втор%s+([^,%.]+)") or ""
    local reader = description:match("читает%s+([^,%.]+)") or ""
    return {
        provider = "aknigi24",
        bookId = tostring(data.bookId),
        title = html_to_text(data.title or "Без названия"),
        author = trim(author),
        reader = trim(reader),
        url = tostring(data.url or ""),
        cover = tostring(data.cover or ""),
        chapterBase = chapter_base,
        chapters = data.chapters
    }, nil
end

local function fetch_book(slug)
    slug = tostring(slug or "")
    if slug == "" or not slug:match("^[%w%-]+$") then return nil, "Некорректный адрес книги" end
    local html, err = fetch_page("/book/" .. slug)
    if not html then return nil, err end
    local book, parse_err = parse_book_page(html)
    if book then book.slug = slug end
    return book, parse_err
end

local function fetch_book_by_id(book_id)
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

local function fetch_knig_search(query)
    local html, err = fetch_knig_page("/search/?q=" .. jarvis.urlencode(query))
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
        return nil, "Полная версия этой книги недоступна для воспроизведения через плеер"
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
        cover = tostring(source_book.cover_square or source_book.cover or ""),
        chapters = chapters
    }, nil
end

local function fetch_knig_book_by_slug(slug)
    slug = tostring(slug or "")
    if slug == "" or not slug:match("^[%w%-]+$") then return nil, "Некорректный адрес книги Knigavuhe" end
    local html, err = fetch_knig_page("/book/" .. slug .. "/")
    if not html then return nil, err end
    local cover = html:match('<img[^>]-src="([^"]*/covers/[^" ]+)"')
    local book_id = cover and cover:match("/covers/(%d+)/") or slug:match("^(%d+)[%-]")
    if not book_id then return nil, "Не найден ID книги на странице Knigavuhe" end
    return fetch_knig_book_by_id(book_id, slug)
end

local function find_preferred_knig_result(results)
    local preferences = load_preferences()
    for _, result in ipairs(results) do
        local saved = preferences[preference_key(result)]
        if type(saved) == "table" and tostring(saved.bookId or "") == tostring(result.bookId) then
            return result
        end
    end
    return nil
end

-- ===== Воспроизведение =====

local function chapter_url(book, n)
    if book.provider == "knigavuhe" then
        for _, chapter in ipairs(book.chapters or {}) do
            if tonumber(chapter.n) == tonumber(n) then return chapter.url end
        end
        return nil
    end
    return book.chapterBase .. tostring(n)
end

local function chapter_title(book, n)
    if book.provider == "knigavuhe" then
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
                ID = book.provider == "knigavuhe"
                    and ("knigavuhe:" .. tostring(book.bookId) .. ":" .. tostring(id))
                    or (tostring(book.bookId) .. ":" .. tostring(id)),
                Title = book.provider == "knigavuhe" and chapter_title(book, id)
                    or ("Глава " .. tostring(id) .. " из " .. tostring(total)),
                Author = book.provider == "knigavuhe"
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

local function save_live_position(audio)
    if not current_book or is_paused then return end
    local pos = tonumber(audio and audio.pos)
    if not pos then return end
    current_book.pos = math.max(0, pos)
    set_position(current_book, current_book.chapter, current_book.pos)
end

local function pause_current()
    if not current_book then return false end
    local audio, owned = read_audio_state()
    if not current_book then return false end
    if owned then save_live_position(audio); stop_audio() end
    is_paused = true
    return true
end

local function stop_current()
    if not current_book then return false end
    local audio, owned = read_audio_state()
    if owned then save_live_position(audio); stop_audio() end
    current_book = nil
    is_paused = false
    return true
end

local function play_chapter(book, chapter_num, pos)
    local url = chapter_url(book, chapter_num)
    if type(url) ~= "string" or url == "" then return nil, "Не найден аудиофайл выбранной главы." end
    local dur = chapter_duration(book, chapter_num)
    dev_log("play_chapter book=" .. tostring(book.bookId) .. " ch=" .. tostring(chapter_num) .. " pos=" .. tostring(pos))
    local ok, result = pcall(jarvis.audio.play, url, {
        start_sec = tonumber(pos) or 0,
        duration = dur
    })
    if not ok or type(result) ~= "table" or result.ok == false or tonumber(result.generation) == nil then
        if ok and type(result) == "table" and result.ok ~= false then stop_audio() end
        local reason = type(result) == "table" and result.error or nil
        return nil, reason and ("Не удалось запустить воспроизведение: " .. tostring(reason))
            or "Не удалось запустить воспроизведение. Проверьте доступность хоста аудиопотока в network_allow."
    end
    current_book = {
        bookId = book.bookId,
        provider = book.provider or "aknigi24",
        title = book.title,
        author = book.author or "",
        reader = book.reader or "",
        slug = book.slug,
        url = book.url,
        cover = book.cover,
        chapterBase = book.chapterBase,
        chapters = book.chapters,
        chapter = tonumber(chapter_num) or 1,
        pos = tonumber(pos) or 0,
        generation = tonumber(result.generation),
        finished = false
    }
    is_paused = false
    set_position(current_book, current_book.chapter, current_book.pos)
    if current_book.provider == "knigavuhe" then remember_preference(current_book) end
    return "Включаю «" .. book.title .. "»" ..
        (book.reader and book.reader ~= "" and (", читает " .. book.reader) or "") ..
        ", " .. chapter_title(book, chapter_num) .. ".", nil
end

local function start_book(book, from_position)
    local map = prune_positions()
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
    return play_chapter(book, chapter, pos)
end

local function resume_book()
    if current_book and current_book.finished then
        local first_chapter = chapter_ids(current_book)[1] or 1
        return play_chapter(current_book, first_chapter, 0)
    end
    if current_book then
        local audio, owned = read_audio_state()
        if not is_paused and owned and audio.playing == true then
            return "Аудиокнига уже играет.", nil
        end
        local pos = math.max(0, (tonumber(current_book.pos) or 0) - 10)
        return play_chapter(current_book, current_book.chapter, pos)
    end

    local positions = prune_positions()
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
    local book, err
    if type(latest_rec) == "table" and latest_rec.provider == "knigavuhe" then
        book, err = fetch_knig_book_by_id(latest_rec.bookId or latest_id, latest_rec.slug)
    else
        book, err = fetch_book_by_id(latest_rec and (latest_rec.bookId or latest_id) or latest_id)
    end
    if not book then return nil, err end
    return start_book(book, true)
end

local function next_chapter()
    if not current_book then return nil, "Ничего не играет." end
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
    if not current_book then return nil, "Ничего не играет." end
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

        if audio.ended == true and not advancing then
            advancing = true
            if not adjacent_chapter(current_book, current_book.chapter, 1) then
                clear_position(current_book)
                current_book.finished = true
            else
                local _, err = next_chapter()
                if err then dev_log("chapter auto-advance failed: " .. tostring(err)) end
            end
            advancing = false
        end
    end)
    if ok then watch_timer_id = id end
end

-- ===== Тексты =====

local function now_playing_text()
    if not current_book then return "Аудиокнига не играет." end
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
        chapter_title(current_book, current_book.chapter) .. ", позиция " .. tostring(math.floor(pos)) .. " секунд."
end

local function search_books(query)
    local results = {}
    local aknigi = fetch_search(query)
    if type(aknigi) == "table" then
        for _, item in ipairs(aknigi) do
            item.provider = "aknigi24"
            results[#results + 1] = item
        end
    end
    local knig = fetch_knig_search(query)
    if type(knig) == "table" then
        for _, item in ipairs(knig) do results[#results + 1] = item end
    end
    if #results == 0 then return nil, "Ничего не найдено ни на Aknigi24, ни на Knigavuhe." end
    return results, nil
end

local function candidate_token(item)
    if item.provider == "knigavuhe" then return "knigavuhe:" .. tostring(item.bookId) end
    return "aknigi24:" .. tostring(item.slug)
end

local function fetch_candidate_book(item)
    if item.provider == "knigavuhe" then
        return fetch_knig_book_by_id(item.bookId, item.slug)
    end
    return fetch_book(item.slug)
end

local function describe_candidate(item)
    local details = { tostring(item.title or item.slug or "Без названия") }
    if item.author and item.author ~= "" then details[#details + 1] = "автор " .. item.author end
    if item.reader and item.reader ~= "" then details[#details + 1] = "читает " .. item.reader end
    details[#details + 1] = item.provider == "knigavuhe" and "Knigavuhe" or "Aknigi24"
    return candidate_token(item) .. " — " .. table.concat(details, "; ")
end

local function resolve_book_query(query)
    local knig_id = query:match("^knigavuhe:(%d+)$")
    if knig_id then return fetch_knig_book_by_id(knig_id) end
    local aknigi_slug = query:match("^aknigi24:([%w%-]+)$")
    if aknigi_slug then return fetch_book(aknigi_slug) end

    local results, err = search_books(query)
    if not results then return nil, err end
    local knig_results = {}
    for _, item in ipairs(results) do
        if item.provider == "knigavuhe" then knig_results[#knig_results + 1] = item end
    end
    local query_norm = norm_cmd(query)
    local preferred = find_preferred_knig_result(knig_results)
    if preferred and query_norm == norm_cmd(preferred.title) then
        return fetch_knig_book_by_id(preferred.bookId, preferred.slug)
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

local function positions_text()
    local map = prune_positions()
    local lines = {}
    for id, rec in pairs(map) do
        if type(rec) == "table" then
            local people = rec.author or ""
            if rec.reader and rec.reader ~= "" then
                people = people .. (people ~= "" and "; " or "") .. "читает " .. rec.reader
            end
            local source = rec.provider == "knigavuhe" and "Knigavuhe" or "Aknigi24"
            lines[#lines + 1] = tostring(rec.title or id) .. (people ~= "" and (" — " .. people) or "") ..
                " (" .. source .. "): глава " .. tostring(rec.chapter) ..
                ", " .. tostring(math.floor(tonumber(rec.pos) or 0)) .. " с"
        end
    end
    if #lines == 0 then return "Сохранённых позиций нет." end
    return table.concat(lines, "\n")
end

return {
    init = function()
        pcall(jarvis.store.set, LEGACY_COOKIE_KEY, nil)
        prune_positions()
        ensure_watch_timer()
        jarvis.status("Аудиокниги SNR93: готов")
    end,

    command = function(text)
        local q = normalize_text(text)

        if q == "найди аудиокнигу" then
            return "Назовите книгу: скажите «найди аудиокнигу <название>»."
        end

        local query = q:match("^найди аудиокнигу%s+(.+)$") or q:match("^поиск аудиокниги%s+(.+)$")
        if query and query ~= "" then
            local results, err = search_books(query)
            if not results then return err end
            local lines = { "Нашёл:" }
            for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS) do
                local item = results[i]
                lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(item)
            end
            return table.concat(lines, "\n")
        end

        local play_query = q:match("^включи аудиокнигу%s+(.+)$") or q:match("^слушай аудиокнигу%s+(.+)$")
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
        if req.action == "clear_positions" then
            pcall(jarvis.store.set, POSITIONS_KEY, "{}")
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
            name = "audiobooks_search",
            description = "Search Aknigi24 and Knigavuhe for audiobooks. Results include stable candidate IDs and, for Knigavuhe, author and reader. If multiple reader variants are found, ask the user which reader they prefer before playback. Start a selected Knigavuhe result with the core play_music tool, source audiobooks-snr93, query exactly knigavuhe:<ID>. The chosen Knigavuhe reader is remembered for future requests. Use core music_control command=next/prev for chapter navigation.",
            parameters = {
                type = "object",
                properties = {
                    query = { type = "string", description = "Название книги" }
                },
                required = { "query" }
            },
            handler = function(args)
                local query = type(args) == "table" and tostring(args.query or "") or ""
                if query == "" then return "Укажите название." end
                local results, err = search_books(query)
                if not results then return err end
                local lines = { "Нашёл:" }
                for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS) do
                    local item = results[i]
                    lines[#lines + 1] = tostring(i) .. ". " .. describe_candidate(item)
                end
                return table.concat(lines, "\n")
            end
        },
        {
            name = "audiobooks_now_playing",
            description = "List the audiobook currently playing or paused, including book title, author, reader, source, current part, and position. Use this to answer which book or books the user is listening to now.",
            parameters = { type = "object", properties = {} },
            handler = function()
                return now_playing_text()
            end
        },

    },

    music = function(req)
        req = type(req) == "table" and req or {}
        local op = tostring(req.op or "state")
        local args = type(req.args) == "table" and req.args or {}

        local function state()
            local audio, owned = read_audio_state()
            local total = current_book and chapter_count(current_book) or 0
            local chapter_label = current_book and ("Глава " .. tostring(current_book.chapter) .. " из " .. tostring(total)) or ""
            local author_label = chapter_label
            local track_id = current_book and tostring(current_book.bookId) or ""
            if current_book and current_book.provider == "knigavuhe" then
                track_id = "knigavuhe:" .. tostring(current_book.bookId)
                author_label = tostring(current_book.author or "")
                if current_book.reader and current_book.reader ~= "" then
                    author_label = author_label .. (author_label ~= "" and " · " or "") .. "читает " .. current_book.reader
                end
                local part_title = chapter_title(current_book, current_book.chapter)
                author_label = author_label .. (author_label ~= "" and " · " or "") .. part_title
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
                source_name = "Аудиокниги SNR93",
                active = current_book ~= nil,
                playing = owned and not current_book.finished and audio.ended ~= true or false,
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
            stop_current()
            return { state = state(), value = true }
        end

        if op == "seek" then
            if not current_book then return { error = "Ничего не играет.", state = state() } end
            local audio, owned = read_audio_state()
            if not current_book then return { error = "Аудиокнига больше не активна.", state = state() } end
            local target_sec = nil
            local delta = tonumber(args.delta)
            local is_abs = args.abs == true
            if delta ~= nil then
                if is_abs then
                    target_sec = delta
                else
                    local cur = owned and (tonumber(audio.pos) or 0) or (current_book.pos or 0)
                    target_sec = cur + delta
                end
            end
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
            local msg, err = play_chapter(current_book, current_book.chapter, target_sec)
            if err then return { error = err, state = state() } end
            current_book.pos = target_sec
            return { state = state(), value = msg }
        end

        if op == "play_id" then
            local id = tostring(args.id or "")
            local knig_book_id, knig_track_id = id:match("^knigavuhe:(%d+):(%d+)$")
            if knig_book_id then
                knig_track_id = tonumber(knig_track_id)
                local book = current_book
                if not book or book.provider ~= "knigavuhe" or tostring(book.bookId) ~= knig_book_id then
                    local fetch_err
                    book, fetch_err = fetch_knig_book_by_id(knig_book_id)
                    if not book then return { error = fetch_err or "Книга Knigavuhe больше недоступна.", state = state() } end
                end
                if not has_chapter(book, knig_track_id) then
                    return { error = "Часть книги Knigavuhe больше недоступна.", state = state() }
                end
                local msg, err = play_chapter(book, knig_track_id, 0)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            local knig_id = id:match("^knigavuhe:(%d+)$")
            if knig_id then
                local book, err = fetch_knig_book_by_id(knig_id)
                if not book then return { error = err or "Книга Knigavuhe больше недоступна.", state = state() } end
                local msg, play_err = start_book(book, true)
                if play_err then return { error = play_err, state = state() } end
                return { value = msg, state = state() }
            end
            local book_id, chapter_num = id:match("^(%d+):(%d+)$")
            chapter_num = tonumber(chapter_num)
            if book_id and chapter_num then
                local book = current_book
                if not book or book.provider == "knigavuhe" or tostring(book.bookId) ~= book_id then
                    local fetch_err
                    book, fetch_err = fetch_book_by_id(book_id)
                    if not book then
                        return { error = fetch_err or "Audiobook is no longer available.", state = state() }
                    end
                end
                if not has_chapter(book, chapter_num) then
                    return { error = "Audiobook chapter is no longer available.", state = state() }
                end
                local msg, err = play_chapter(book, chapter_num, 0)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            if not id:match("^%d+$") then
                return { error = "Invalid audiobook chapter ID.", state = state() }
            end
            local book, err = fetch_book_by_id(id)
            if not book then
                return { error = err or "Audiobook is no longer available.", state = state() }
            end
            local msg, err = start_book(book, true)
            if err then return { error = err, state = state() } end
            return { value = msg, state = state() }
        end
        if op == "play" then
            local query = tostring(args.query or args.id or "")
            if query == "" or args.autoplay == true or query == "продолжи" or query == "продолжить" then
                local msg, err = resume_book()
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            if query:match("^%d+$") then
                local book, err = fetch_book(query)
                if book then
                    local msg, play_err = start_book(book, true)
                    if play_err then return { error = play_err, state = state() } end
                    return { value = msg, state = state() }
                end
            end
            local book, book_err = resolve_book_query(query)
            if not book then return { value = book_err or "Ничего не найдено.", state = state() } end
            local msg, play_err = start_book(book, true)
            if play_err then return { error = play_err, state = state() } end
            return { value = msg, state = state() }
        end

        if op == "library" then
            return {
                value = {
                    liked = false,
                    playlists = empty_array(),
                    items = empty_array(),
                    albums = empty_array(),
                    artists = empty_array()
                },
                state = state()
            }
        end

        return { error = "Операция не поддерживается: " .. op, state = state() }
    end
}

