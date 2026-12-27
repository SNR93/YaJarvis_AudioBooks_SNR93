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
                ID = (book.provider == "knigavuhe" or book.provider == "aknigame")
                    and (book.provider .. ":" .. tostring(book.bookId) .. ":" .. tostring(id))
                    or (tostring(book.bookId) .. ":" .. tostring(id)),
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
