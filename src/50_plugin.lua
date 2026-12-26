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
