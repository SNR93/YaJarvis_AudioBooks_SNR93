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
