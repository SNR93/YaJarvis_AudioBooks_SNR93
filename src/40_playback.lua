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
