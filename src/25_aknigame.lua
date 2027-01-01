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
