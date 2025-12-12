-- Удаляем предыдущую версию функции, если она существует
DROP FUNCTION IF EXISTS show_transferred_points();

-- Возвращает список участников с учётом взаимных проверок: 
-- показывает, у кого остался положительный баланс помощи после вычета взаимных сессий
CREATE OR REPLACE FUNCTION show_transferred_points()
RETURNS TABLE (
    checker VARCHAR,   -- Проверяющий
    checked VARCHAR,   -- Проверяемый
    points INTEGER     -- Чистое количество переданных баллов
) AS $$
BEGIN
    RETURN QUERY
    WITH mutual_interactions AS (
        -- Все пары, где есть хотя бы одна проверка в любом направлении
        SELECT 
            t1.checkingpeer AS peer1,
            t1.checkedpeer AS peer2,
            t1.pointsamount AS forward,
            COALESCE(t2.pointsamount, 0) AS backward
        FROM transferredpoints t1
        LEFT JOIN transferredpoints t2 
            ON t1.checkingpeer = t2.checkedpeer 
            AND t1.checkedpeer = t2.checkingpeer
    ),
    net_balance AS (
        -- Рассчитываем разницу, если она положительна в одном направлении
        SELECT 
            peer1 AS checker,
            peer2 AS checked,
            forward - backward AS net
        FROM mutual_interactions
        WHERE forward > backward

        UNION ALL

        -- Добавляем односторонние проверки (нет ответной)
        SELECT 
            checkingpeer,
            checkedpeer,
            pointsamount
        FROM transferredpoints t
        WHERE NOT EXISTS (
            SELECT 1 FROM transferredpoints t2
            WHERE t.checkingpeer = t2.checkedpeer
              AND t.checkedpeer = t2.checkingpeer
        )
    )
    -- Фильтруем только положительные значения и сортируем
    SELECT checker, checked, net::INTEGER
    FROM net_balance
    WHERE net > 0
    ORDER BY checker, checked;
END;
$$ LANGUAGE plpgsql;


-- Список успешно завершённых заданий с указанием полученного опыта
CREATE OR REPLACE FUNCTION show_successful_checks()
RETURNS TABLE (
    peer_name VARCHAR,
    task_name VARCHAR,
    earned_xp INTEGER
) AS $$
BEGIN
    RETURN QUERY
    SELECT 
        c.peer,
        c.task,
        x.xpamount
    FROM checks c
    JOIN p2p p ON c.id = p."Check"
    JOIN xp x ON c.id = x."Check"
    WHERE p.state = 'Success'
    ORDER BY c.peer, c.task;
END;
$$ LANGUAGE plpgsql;


-- Определяет участников, оставшихся в кампусе на протяжении всего указанного дня
-- (либо только вошли, либо вошли и не вышли)
CREATE OR REPLACE FUNCTION find_all_day_students(check_date DATE)
RETURNS TABLE (peer_name VARCHAR) AS $$
BEGIN
    RETURN QUERY
    SELECT peer
    FROM timetracking
    WHERE date = check_date
    GROUP BY peer
    HAVING COUNT(CASE WHEN state = 2 THEN 1 END) = 0  -- нет выхода
        OR COUNT(*) = 1;  -- только одна запись (вход без выхода)
END;
$$ LANGUAGE plpgsql;


-- Рассчитывает общий вклад каждого участника: сколько баллов он отдал и получил
-- Положительный баланс — больше помогал, отрицательный — больше пользовался помощью
CREATE OR REPLACE PROCEDURE calculate_peer_points(IN result_cursor REFCURSOR)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH contributions AS (
        -- Полученные баллы (другие проверяли его)
        SELECT checkingpeer AS peer, SUM(pointsamount) AS net
        FROM transferredpoints
        GROUP BY checkingpeer

        UNION ALL

        -- Отданные баллы (он проверял других)
        SELECT checkedpeer, -SUM(pointsamount)
        FROM transferredpoints
        GROUP BY checkedpeer
    )
    SELECT 
        peer,
        COALESCE(SUM(net), 0) AS total_points
    FROM contributions
    GROUP BY peer
    ORDER BY total_points DESC;
END;
$$ LANGUAGE plpgsql;


-- Аналогичный расчёт, но на основе чистых (взаимно скорректированных) передач
CREATE OR REPLACE PROCEDURE calculate_net_peer_points(IN result_cursor REFCURSOR)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH balanced_exchanges AS (
        SELECT checker AS peer, points FROM show_transferred_points()
        UNION ALL
        SELECT checked, -points FROM show_transferred_points()
    )
    SELECT 
        peer,
        COALESCE(SUM(points), 0) AS net_total
    FROM balanced_exchanges
    GROUP BY peer
    ORDER BY net_total DESC;
END;
$$ LANGUAGE plpgsql;


-- Для каждого дня определяет задание, сданное наибольшее количество раз
CREATE OR REPLACE PROCEDURE find_daily_popular_tasks(IN result_cursor REFCURSOR)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH daily_task_counts AS (
        SELECT date, task, COUNT(*) AS cnt
        FROM checks
        GROUP BY date, task
    ),
    max_per_day AS (
        SELECT date, MAX(cnt) AS max_cnt
        FROM daily_task_counts
        GROUP BY date
    )
    SELECT dtc.date, dtc.task
    FROM daily_task_counts dtc
    JOIN max_per_day mpd ON dtc.date = mpd.date AND dtc.cnt = mpd.max_cnt
    ORDER BY dtc.date;
END;
$$ LANGUAGE plpgsql;


-- Находит участников, завершивших все задания определённого блока (по префиксу названия)
CREATE OR REPLACE PROCEDURE find_block_completers(
    IN result_cursor REFCURSOR,
    IN block_prefix VARCHAR
)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH block_items AS (
        SELECT title FROM tasks WHERE title LIKE block_prefix || '%'
    ),
    completers AS (
        SELECT 
            c.peer,
            MAX(c.date) AS last_completion
        FROM checks c
        JOIN xp ON c.id = xp."Check"
        WHERE c.task IN (SELECT title FROM block_items)
        GROUP BY c.peer
        HAVING COUNT(DISTINCT c.task) = (SELECT COUNT(*) FROM block_items)
    )
    SELECT peer, last_completion
    FROM completers
    ORDER BY last_completion;
END;
$$ LANGUAGE plpgsql;


-- Формирует рекомендации по проверяющим на основе дружеских связей:
-- для каждого участника выбирает того, кого чаще всего рекомендуют его друзья
CREATE OR REPLACE PROCEDURE get_recommendations(IN result_cursor REFCURSOR)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH friend_based_suggestions AS (
        SELECT 
            f.peer1 AS requester,
            r.recommendedpeer AS candidate
        FROM friends f
        JOIN recommendations r ON f.peer2 = r.peer
        WHERE f.peer1 != r.recommendedpeer
    ),
    ranked_suggestions AS (
        SELECT 
            requester,
            candidate,
            ROW_NUMBER() OVER (
                PARTITION BY requester 
                ORDER BY COUNT(*) DESC
            ) AS rank
        FROM friend_based_suggestions
        GROUP BY requester, candidate
    )
    SELECT requester AS peer, candidate AS recommended
    FROM ranked_suggestions
    WHERE rank = 1
    ORDER BY peer;
END;
$$ LANGUAGE plpgsql;


-- Сравнивает вовлечённость участников в два учебных блока по префиксам
-- Возвращает доли тех, кто начал хотя бы один, оба или ни один
CREATE OR REPLACE PROCEDURE analyze_block_start(
    IN result_cursor REFCURSOR,
    IN block1_name VARCHAR,
    IN block2_name VARCHAR
)
AS $$
DECLARE
    total_count INTEGER;
BEGIN
    SELECT COUNT(*) INTO total_count FROM peers;
    IF total_count = 0 THEN total_count := 1; END IF;

    OPEN result_cursor FOR
    WITH b1 AS (SELECT DISTINCT peer FROM checks WHERE task LIKE block1_name || '%'),
         b2 AS (SELECT DISTINCT peer FROM checks WHERE task LIKE block2_name || '%'),
         both_blocks AS (SELECT peer FROM b1 INTERSECT SELECT peer FROM b2),
         none AS (
             SELECT nickname FROM peers
             WHERE nickname NOT IN (SELECT peer FROM b1)
               AND nickname NOT IN (SELECT peer FROM b2)
         )
    SELECT 
        ROUND((SELECT COUNT(*)::NUMERIC FROM b1) / total_count * 100, 2) AS block1_started,
        ROUND((SELECT COUNT(*)::NUMERIC FROM b2) / total_count * 100, 2) AS block2_started,
        ROUND((SELECT COUNT(*)::NUMERIC FROM both_blocks) / total_count * 100, 2) AS both_started,
        ROUND((SELECT COUNT(*)::NUMERIC FROM none) / total_count * 100, 2) AS none_started;
END;
$$ LANGUAGE plpgsql;


-- Анализ сдачи заданий в день рождения: считает долю успешных и проваленных попыток
CREATE OR REPLACE PROCEDURE analyze_birthday_checks(IN result_cursor REFCURSOR)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH birthday_attempts AS (
        SELECT 
            c.peer,
            p2p.state
        FROM checks c
        JOIN peers p ON c.peer = p.nickname
        JOIN p2p ON c.id = p2p."Check"
        WHERE EXTRACT(MONTH FROM c.date) = EXTRACT(MONTH FROM p.birthday)
          AND EXTRACT(DAY FROM c.date) = EXTRACT(DAY FROM p.birthday)
          AND p2p.state IN ('Success', 'Failure')
    ),
    stats AS (
        SELECT 
            COUNT(CASE WHEN state = 'Success' THEN 1 END) AS ok,
            COUNT(CASE WHEN state = 'Failure' THEN 1 END) AS fail,
            COUNT(*) AS total
        FROM birthday_attempts
    )
    SELECT 
        CASE WHEN total = 0 THEN 0 ELSE ROUND(ok::NUMERIC / total * 100, 2) END AS success_rate,
        CASE WHEN total = 0 THEN 0 ELSE ROUND(fail::NUMERIC / total * 100, 2) END AS failure_rate
    FROM stats;
END;
$$ LANGUAGE plpgsql;


-- Выявляет участников, сдавших задания A и B, но не сдавших C
CREATE OR REPLACE PROCEDURE find_peers_with_pattern(
    IN result_cursor REFCURSOR,
    IN task1_name VARCHAR,
    IN task2_name VARCHAR,
    IN task3_name VARCHAR
)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH t1 AS (SELECT DISTINCT c.peer FROM checks c JOIN xp ON c.id = xp."Check" WHERE c.task = task1_name),
         t2 AS (SELECT DISTINCT c.peer FROM checks c JOIN xp ON c.id = xp."Check" WHERE c.task = task2_name),
         not_t3 AS (
             SELECT nickname FROM peers
             EXCEPT
             SELECT DISTINCT c.peer FROM checks c JOIN xp ON c.id = xp."Check" WHERE c.task = task3_name
         )
    SELECT peer FROM t1
    INTERSECT SELECT peer FROM t2
    INTERSECT SELECT peer FROM not_t3
    ORDER BY peer;
END;
$$ LANGUAGE plpgsql;


-- Для каждого задания вычисляет глубину его позиции в иерархии (сколько предков)
CREATE OR REPLACE FUNCTION count_parent_tasks()
RETURNS TABLE (
    task_name VARCHAR,
    parent_count INTEGER
) AS $$
BEGIN
    RETURN QUERY
    WITH RECURSIVE hierarchy AS (
        SELECT title, parenttask, 0 AS depth
        FROM tasks
        WHERE parenttask IS NULL

        UNION ALL

        SELECT t.title, t.parenttask, h.depth + 1
        FROM tasks t
        JOIN hierarchy h ON t.parenttask = h.title
    )
    SELECT title, MAX(depth)
    FROM hierarchy
    GROUP BY title
    ORDER BY title;
END;
$$ LANGUAGE plpgsql;


-- Находит дни, в которые произошло не менее N успешных проверок подряд с высоким XP (>80% от максимума)
CREATE OR REPLACE PROCEDURE find_lucky_days(
    IN result_cursor REFCURSOR,
    IN min_streak INTEGER
)
AS $$
BEGIN
    OPEN result_cursor FOR
    WITH high_quality_checks AS (
        SELECT 
            c.date,
            p2p.time,
            ROW_NUMBER() OVER (PARTITION BY c.date ORDER BY p2p.time) AS seq
        FROM checks c
        JOIN p2p ON c.id = p2p."Check"
        JOIN xp ON c.id = xp."Check"
        JOIN tasks t ON c.task = t.title
        WHERE p2p.state = 'Success'
          AND xp.xpamount >= t.maxxp * 0.8
    ),
    streak_groups AS (
        SELECT 
            date,
            seq - ROW_NUMBER() OVER (PARTITION BY date ORDER BY seq) AS grp
        FROM high_quality_checks
    ),
    streak_lengths AS (
        SELECT date, COUNT(*) AS len
        FROM streak_groups
        GROUP BY date, grp
    )
    SELECT DISTINCT date
    FROM streak_lengths
    WHERE len >= min_streak
    ORDER BY date;
END;
$$ LANGUAGE plpgsql;


-- Возвращает участника (или участников) с наибольшей суммой XP
CREATE OR REPLACE FUNCTION find_xp_leader()
RETURNS TABLE (
    peer_name VARCHAR,
    total_xp BIGINT
) AS $$
BEGIN
    RETURN QUERY
    WITH totals AS (
        SELECT c.peer, SUM(x.xpamount) AS xp_sum
        FROM checks c
        JOIN xp x ON c.id = x."Check"
        GROUP BY c.peer
    )
    SELECT peer, xp_sum
    FROM totals
    WHERE xp_sum = (SELECT MAX(xp_sum) FROM totals)
    ORDER BY peer;
END;
$$ LANGUAGE plpgsql;


-- Определяет участников, которые заходили до указанного времени как минимум N раз
CREATE OR REPLACE PROCEDURE find_early_birds(
    IN result_cursor REFCURSOR,
    IN early_time TIME,
    IN min_entries INTEGER
)
AS $$
BEGIN
    OPEN result_cursor FOR
    SELECT 
        peer,
        COUNT(DISTINCT date) AS early_visits
    FROM timetracking
    WHERE state = 1 AND time < early_time
    GROUP BY peer
    HAVING COUNT(DISTINCT date) >= min_entries
    ORDER BY early_visits DESC, peer;
END;
$$ LANGUAGE plpgsql;


-- Находит участников, покидавших кампус в течение последних N дней как минимум M раз
CREATE OR REPLACE PROCEDURE find_frequent_exiters(
    IN result_cursor REFCURSOR,
    IN days_back INTEGER,
    IN min_exits INTEGER
)
AS $$
DECLARE
    since_date DATE := CURRENT_DATE - days_back;
BEGIN
    OPEN result_cursor FOR
    SELECT 
        peer,
        COUNT(DISTINCT date) AS exit_days
    FROM timetracking
    WHERE state = 2 AND date >= since_date
    GROUP BY peer
    HAVING COUNT(DISTINCT date) >= min_exits
    ORDER BY exit_days DESC, peer;
END;
$$ LANGUAGE plpgsql;


-- Для каждого месяца рассчитывает, какой процент входов в этот месяц (у рожденных в нём) был до полудня
CREATE OR REPLACE FUNCTION calculate_early_entry_stats()
RETURNS TABLE (
    month_name VARCHAR,
    early_percent NUMERIC
) AS $$
BEGIN
    RETURN QUERY
    WITH months AS (
        SELECT month_num, INITCAP(TO_CHAR(DATE '2000-01-01' + (month_num - 1) * INTERVAL '1 month', 'Month')) AS name
        FROM generate_series(1, 12) AS month_num
    ),
    early_in_month AS (
        SELECT 
            EXTRACT(MONTH FROM p.birthday)::INT AS m,
            COUNT(*) AS early
        FROM timetracking t
        JOIN peers p ON t.peer = p.nickname
        WHERE t.state = 1
          AND EXTRACT(MONTH FROM t.date) = EXTRACT(MONTH FROM p.birthday)
          AND t.time < '12:00:00'
        GROUP BY m
    ),
    total_in_month AS (
        SELECT 
            EXTRACT(MONTH FROM p.birthday)::INT AS m,
            COUNT(*) AS total
        FROM timetracking t
        JOIN peers p ON t.peer = p.nickname
        WHERE t.state = 1
          AND EXTRACT(MONTH FROM t.date) = EXTRACT(MONTH FROM p.birthday)
        GROUP BY m
    )
    SELECT 
        m.name,
        COALESCE(ROUND(COALESCE(e.early, 0)::NUMERIC / NULLIF(t.total, 0) * 100, 1), 0)
    FROM months m
    LEFT JOIN early_in_month e ON m.month_num = e.m
    LEFT JOIN total_in_month t ON m.month_num = t.m
    ORDER BY m.month_num;
END;
$$ LANGUAGE plpgsql;


-- Запуск краткой проверки нескольких ключевых функций для быстрой диагностики
CREATE OR REPLACE PROCEDURE test_all_functions()
AS $$
DECLARE
    r RECORD;
BEGIN
    RAISE NOTICE '--- Диагностика системы ---';
    
    RAISE NOTICE 'Чистые передачи (макс. 5):';
    FOR r IN SELECT * FROM show_transferred_points() LIMIT 5 LOOP
        RAISE NOTICE '  % → %: %', r.checker, r.checked, r.points;
    END LOOP;

    RAISE NOTICE 'Успешные сдачи (макс. 5):';
    FOR r IN SELECT * FROM show_successful_checks() LIMIT 5 LOOP
        RAISE NOTICE '  %: % → % XP', r.peer_name, r.task_name, r.earned_xp;
    END LOOP;

    RAISE NOTICE 'Лидер по XP:';
    FOR r IN SELECT * FROM find_xp_leader() LOOP
        RAISE NOTICE '  %: % XP', r.peer_name, r.total_xp;
    END LOOP;

    RAISE NOTICE 'Ранние входы по месяцам рождения:';
    FOR r IN SELECT * FROM calculate_early_entry_stats() LOOP
        RAISE NOTICE '  %: %%%', TRIM(r.month_name), r.early_percent;
    END LOOP;

    RAISE NOTICE '--- Проверка завершена ---';
END;
$$ LANGUAGE plpgsql;