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
        chapter_title(current_book, current_book.chapter) .. ", позиция " .. tostring(math.floor(pos)) .. " секунд." ..
        (current_book.last_error and current_book.last_error ~= "" and (" Ошибка потока: " .. current_book.last_error .. ".") or "")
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

local function search_books(query)
    local results = {}
    local enabled_sources = 0
    local restricted_knig_count = 0
    if source_enabled("aknigi24") then
        enabled_sources = enabled_sources + 1
        local aknigi = fetch_search(query)
        if type(aknigi) == "table" then
            for _, item in ipairs(aknigi) do
                item.provider = "aknigi24"
                results[#results + 1] = item
            end
        end
    end
    if source_enabled("knigavuhe") then
        enabled_sources = enabled_sources + 1
        local knig = fetch_knig_search(query)
        if type(knig) == "table" then
            local checked = 0
            for _, item in ipairs(knig) do
                if checked >= MAX_KNIG_RESULTS then break end
                checked = checked + 1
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
    end
    if source_enabled("aknigame") then
        enabled_sources = enabled_sources + 1
        local aknigame = fetch_aknigame_search(query)
        if type(aknigame) == "table" then
            local checked = 0
            for _, item in ipairs(aknigame) do
                if checked >= MAX_AKNIGAME_RESULTS then break end
                checked = checked + 1
                results[#results + 1] = item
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
    if item.provider == "knigavuhe" then return "knigavuhe:" .. tostring(item.bookId) end
    if item.provider == "aknigame" then return "aknigame:" .. tostring(item.bookId) .. ":" .. tostring(item.slug) end
    return "aknigi24:" .. tostring(item.slug)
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

local function resolve_book_query(query)
    local knig_id = query:match("^knigavuhe:(%d+)$")
    if knig_id then
        if not source_enabled("knigavuhe") then return nil, "Источник Knigavuhe выключен в настройках плагина." end
        return fetch_knig_book_by_id(knig_id)
    end
    local aknigi_slug = query:match("^aknigi24:([%w%-]+)$")
    if aknigi_slug then
        if not source_enabled("aknigi24") then return nil, "Источник Aknigi24 выключен в настройках плагина." end
        return fetch_book(aknigi_slug)
    end
    local aknigame_id, aknigame_slug = query:match("^aknigame:(%d+):([%w%-_]+)$")
    if aknigame_id then
        if not source_enabled("aknigame") then return nil, "Источник Akniga.me выключен в настройках плагина." end
        return fetch_aknigame_book_by_id(aknigame_id, aknigame_slug)
    end

    local results, err = search_books(query)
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

    on_uninstall = function()
        if watch_timer_id ~= nil and jarvis.timers and jarvis.timers.cancel then
            pcall(jarvis.timers.cancel, watch_timer_id)
            watch_timer_id = nil
        end
        if current_book then stop_current() end
        pcall(jarvis.store.set, POSITIONS_KEY, nil)
        pcall(jarvis.store.set, PREFERENCES_KEY, nil)
        pcall(jarvis.store.set, LEGACY_COOKIE_KEY, nil)
    end,

    configure = function()
        if current_book and not source_enabled(current_book.provider or "aknigi24") then
            local title = current_book.title
            local provider = current_book.provider or "aknigi24"
            stop_current()
            jarvis.status("Источник " .. source_label(provider) .. " выключен. «" .. tostring(title) ..
                "» остановлена, позиция сохранена.")
        end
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
        local seek_delta = parse_seek_command(q)
        if seek_delta and (current_book ~= nil or q:find("книг", 1, true) ~= nil) then
            local msg, err = seek_current(seek_delta)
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
        if req.action == "manage-books" then
            local function sorted_records()
                local positions = prune_positions()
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

            local function page_prompt(records, first)
                local page_size = 96
                first = math.max(1, math.min(math.floor(tonumber(first) or 1), #records))
                local last = math.min(#records, first + page_size - 1)
                local options = {}
                for index = first, last do
                    options[#options + 1] = {
                        value = records[index].key,
                        label = book_label(records[index])
                    }
                end
                if first > 1 then
                    options[#options + 1] = { value = "__page:" .. tostring(math.max(1, first - page_size)), label = "← Предыдущие книги" }
                end
                if last < #records then
                    options[#options + 1] = { value = "__page:" .. tostring(last + 1), label = "Следующие книги →" }
                end
                return {
                    prompt = {
                        step = "choose-book",
                        type = "select",
                        label = "Выберите книгу для удаления",
                        options = options
                    }
                }
            end

            if req.step == "confirm-delete" then
                if req.value == "cancel" then return { message = "Удаление отменено." } end
                local position_key = tostring(req.value or ""):match("^delete:(.+)$")
                if not position_key then return { message = "Не удалось определить книгу для удаления." } end
                local positions = prune_positions()
                local record = positions[position_key]
                if type(record) ~= "table" then return { message = "Книга уже отсутствует в отслеживаемых." } end
                local title = tostring(record.title or position_key)
                local was_playing = current_book and book_position_key(current_book) == position_key or false
                if was_playing then stop_current() end
                positions = prune_positions()
                positions[position_key] = nil
                local saved = pcall(jarvis.store.set, POSITIONS_KEY, jarvis.json.encode(positions))
                if not saved then return { message = "Не получилось сохранить удаление книги. Попробуйте ещё раз." } end
                return {
                    message = "Удалил «" .. title .. "» из отслеживаемых книг." ..
                        (was_playing and " Воспроизведение остановлено." or "")
                }
            end

            local positions, records = sorted_records()
            if #records == 0 then return { message = "Отслеживаемых книг нет." } end
            if req.step == "choose-book" then
                local next_page = tostring(req.value or ""):match("^__page:(%d+)$")
                if next_page then return page_prompt(records, tonumber(next_page)) end
                local position_key = tostring(req.value or "")
                local record = positions[position_key]
                if type(record) ~= "table" then return { message = "Книга уже отсутствует в отслеживаемых." } end
                return {
                    prompt = {
                        step = "confirm-delete",
                        type = "select",
                        label = "Удалить «" .. tostring(record.title or position_key) .. "»?",
                        options = {
                            { value = "cancel", label = "Оставить книгу" },
                            { value = "delete:" .. position_key, label = "Удалить книгу" }
                        }
                    }
                }
            end
            return page_prompt(records, 1)
        end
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
            description = "Search Aknigi24, Knigavuhe, and Akniga.me for complete audiobooks playable in the player. Restricted or incomplete versions are excluded. Results include source, author, and reader where available. If multiple reader variants are found, ask the user which reader they prefer before playback. Start a selected result with the core play_music tool, source audiobooks-snr93, and the exact candidate ID returned by this tool. The chosen reader is remembered for future requests. Use core music_control command=next/prev for chapter navigation.",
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
                for i = 1, math.min(#results, MAX_SEARCH_RESULTS + MAX_KNIG_RESULTS + MAX_AKNIGAME_RESULTS) do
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
            elseif current_book and current_book.provider == "aknigame" then
                track_id = "aknigame:" .. tostring(current_book.bookId) .. ":" .. tostring(current_book.slug)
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
            local delta = tonumber(args.delta)
            local is_abs = args.abs == true
            if delta ~= nil and not is_abs then
                if math.abs(delta) > 100000 then delta = delta / 1000 end
                local msg, err = seek_current(delta)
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
            local msg, err = play_chapter(current_book, current_book.chapter, target_sec)
            if err then return { error = err, state = state() } end
            current_book.pos = target_sec
            return { state = state(), value = msg }
        end

        if op == "search" then
            local query = trim(args.query or args.q or "")
            if query == "" then
                return { value = { items = empty_array(), tracks = empty_array() }, state = state() }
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
                        and ("aknigame:" .. tostring(book.bookId) .. ":" .. tostring(book.slug))
                        or (provider == "knigavuhe" and ("knigavuhe:" .. tostring(book.bookId)) or tostring(book.bookId))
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
            local aknigame_book_id, aknigame_slug, aknigame_chapter = id:match("^aknigame:(%d+):([%w%-_]+):(%d+)$")
            if aknigame_book_id then
                if not source_enabled("aknigame") then
                    return { error = "Источник Akniga.me выключен в настройках плагина.", state = state() }
                end
                local chapter = tonumber(aknigame_chapter)
                local book = current_book
                if not book or book.provider ~= "aknigame" or tostring(book.bookId) ~= aknigame_book_id then
                    local fetch_err
                    book, fetch_err = fetch_aknigame_book_by_id(aknigame_book_id, aknigame_slug)
                    if not book then return { error = fetch_err or "Книга Akniga.me больше недоступна.", state = state() } end
                end
                if not has_chapter(book, chapter) then
                    return { error = "Глава книги Akniga.me больше недоступна.", state = state() }
                end
                local msg, err = play_chapter(book, chapter, 0)
                if err then return { error = err, state = state() } end
                return { value = msg, state = state() }
            end
            local aknigame_id, aknigame_book_slug = id:match("^aknigame:(%d+):([%w%-_]+)$")
            if aknigame_id then
                if not source_enabled("aknigame") then
                    return { error = "Источник Akniga.me выключен в настройках плагина.", state = state() }
                end
                local book, err = fetch_aknigame_book_by_id(aknigame_id, aknigame_book_slug)
                if not book then return { error = err or "Книга Akniga.me больше недоступна.", state = state() } end
                local msg, play_err = start_book(book, true)
                if play_err then return { error = play_err, state = state() } end
                return { value = msg, state = state() }
            end
            local knig_book_id, knig_track_id = id:match("^knigavuhe:(%d+):(%d+)$")
            if knig_book_id then
                if not source_enabled("knigavuhe") then
                    return { error = "Источник Knigavuhe выключен в настройках плагина.", state = state() }
                end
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
                if not source_enabled("knigavuhe") then
                    return { error = "Источник Knigavuhe выключен в настройках плагина.", state = state() }
                end
                local book, err = fetch_knig_book_by_id(knig_id)
                if not book then return { error = err or "Книга Knigavuhe больше недоступна.", state = state() } end
                local msg, play_err = start_book(book, true)
                if play_err then return { error = play_err, state = state() } end
                return { value = msg, state = state() }
            end
            local book_id, chapter_num = id:match("^(%d+):(%d+)$")
            chapter_num = tonumber(chapter_num)
            if book_id and chapter_num then
                if not source_enabled("aknigi24") then
                    return { error = "Источник Aknigi24 выключен в настройках плагина.", state = state() }
                end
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
            if not source_enabled("aknigi24") then
                return { error = "Источник Aknigi24 выключен в настройках плагина.", state = state() }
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
            local positions = prune_positions()
            local books = {}
            for key, record in pairs(positions) do
                if type(record) == "table" and trim(record.title) ~= "" then
                    local provider = record.provider or tostring(key):match("^(%a+):") or "aknigi24"
                    if source_enabled(provider) then
                        local book_id = tostring(record.bookId or tostring(key):gsub("^%a+:", ""))
                        local cover_base = provider == "knigavuhe" and KNIG_BASE or (provider == "aknigame" and AKNIGAME_BASE or BASE)
                        local cover = normalize_cover_url(record.cover, cover_base)
                        if cover == "" then
                            local refreshed = fetch_fresh_book(record)
                            if refreshed then
                                set_position(refreshed, record.chapter, record.pos)
                                cover = normalize_cover_url(refreshed.cover, cover_base)
                                record.cover = cover
                                record.chapterCount = type(refreshed.chapters) == "table" and #refreshed.chapters or record.chapterCount
                                record.title = refreshed.title or record.title
                                record.author = refreshed.author or record.author
                                record.reader = refreshed.reader or record.reader
                            end
                        end
                        local author = trim(record.author)
                        if trim(record.reader) ~= "" then
                            author = author .. (author ~= "" and " · " or "") .. "озв. " .. trim(record.reader)
                        end
                        local progress = tracked_status(record)
                        if progress ~= "" then author = author .. (author ~= "" and " · " or "") .. progress end
                        books[#books + 1] = {
                            ID = "tracked:" .. provider .. ":" .. book_id,
                            Title = tostring(record.title),
                            Author = author,
                            kind = "playlist",
                            Art = cover,
                            Thumb = cover,
                            Count = tonumber(record.chapterCount) or 0,
                            source = "audiobooks-snr93"
                        }
                    end
                end
            end
            table.sort(books, function(a, b) return norm_cmd(a.Title) < norm_cmd(b.Title) end)
            return {
                value = {
                    liked = false,
                    playlists = books,
                    items = books,
                    sections = empty_array(),
                    albums = empty_array(),
                    artists = empty_array()
                },
                state = state()
            }
        end

        if op == "playlist_items" or op == "playlist_tracks" then
            local playlist_id = tostring(args.id or args.playlist_id or "")
            local provider, book_id = playlist_id:match("^tracked:(aknigi24):(%d+)$")
            if not provider then provider, book_id = playlist_id:match("^tracked:(knigavuhe):(%d+)$") end
            if not provider then provider, book_id = playlist_id:match("^tracked:(aknigame):(%d+)$") end
            if not provider then return { error = "Книга не найдена в списке плейлистов.", state = state() } end
            local positions = prune_positions()
            local position_key = (provider == "knigavuhe" or provider == "aknigame") and (provider .. ":" .. book_id) or book_id
            local record = positions[position_key]
            if type(record) ~= "table" then return { error = "Книга больше не сохранена в плейлистах.", state = state() } end
            local book, fetch_error = fetch_fresh_book(record)
            if not book then return { error = fetch_error or "Не удалось загрузить главы книги.", state = state() } end
            set_position(book, record.chapter, record.pos)
            positions = prune_positions()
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
                local track_id = provider == "aknigame"
                    and ("aknigame:" .. book_id .. ":" .. tostring(book.slug) .. ":" .. tostring(chapter_id))
                    or (provider == "knigavuhe"
                        and ("knigavuhe:" .. book_id .. ":" .. tostring(chapter_id))
                        or (book_id .. ":" .. tostring(chapter_id)))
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
