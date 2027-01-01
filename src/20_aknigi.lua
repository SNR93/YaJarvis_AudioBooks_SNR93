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
