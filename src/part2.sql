-- Процедура для регистрации этапов рецензирования между участниками
-- Обеспечивает корректное начало и завершение проверки задания
CREATE OR REPLACE PROCEDURE add_peer_review(
    checked_peer VARCHAR,      -- Имя того, чью работу проверяют
    checking_peer VARCHAR,     -- Имя участника, выполняющего проверку
    task_name TEXT,            -- Название задания
    p2p_status check_status,   -- Этап: 'Start', 'Success' или 'Failure'
    p2p_time TIME              -- Точное время события
) AS $$
DECLARE
    check_id BIGINT;
BEGIN
    -- Начало новой сессии проверки
    IF p2p_status = 'Start' THEN
        -- Убеждаемся, что активная проверка между этими участниками отсутствует
        IF NOT EXISTS (
            SELECT 1
            FROM p2p
            JOIN checks ON p2p."Check" = checks.id
            WHERE p2p.checkingpeer = checking_peer
              AND checks.peer = checked_peer
              AND checks.task = task_name
              AND p2p.state = 'Start'
        ) THEN
            -- Создаём запись о попытке сдачи
            INSERT INTO checks (peer, task, date)
            VALUES (checked_peer, task_name, CURRENT_DATE)
            RETURNING id INTO check_id;

            -- Фиксируем старт рецензирования
            INSERT INTO p2p ("Check", checkingpeer, state, time)
            VALUES (check_id, checking_peer, 'Start', p2p_time);

            RAISE NOTICE 'Сессия проверки инициирована. ID: %', check_id;
        ELSE
            RAISE EXCEPTION 'Активная проверка уже существует для этой пары и задания.';
        END IF;
    ELSE
        -- Завершение ранее начатой проверки
        SELECT checks.id INTO check_id
        FROM p2p
        JOIN checks ON p2p."Check" = checks.id
        WHERE checks.peer = checked_peer
          AND checks.task = task_name
          AND p2p.checkingpeer = checking_peer
          AND p2p.state = 'Start'
        ORDER BY p2p.time DESC
        LIMIT 1;

        IF check_id IS NULL THEN
            RAISE EXCEPTION 'Невозможно завершить проверку: не найдено активной сессии.';
        END IF;

        INSERT INTO p2p ("Check", checkingpeer, state, time)
        VALUES (check_id, checking_peer, p2p_status, p2p_time);

        RAISE NOTICE 'Проверка % завершена с результатом: %', check_id, p2p_status;
    END IF;
END;
$$ LANGUAGE plpgsql;


-- Процедура для управления автоматической верификацией (Verter)
-- Выполняется только после успешного прохождения P2P-рецензии
CREATE OR REPLACE PROCEDURE add_verter_review(
    checked_peer VARCHAR,        -- Участник, чья работа проходит автопроверку
    task_name TEXT,              -- Название задания
    verter_status check_status,  -- 'Start', 'Success' или 'Failure'
    verter_time TIME             -- Время выполнения
) AS $$
DECLARE
    last_success_check BIGINT;
BEGIN
    -- Ищем последнюю P2P-проверку с положительным исходом
    SELECT checks.id INTO last_success_check
    FROM p2p
    JOIN checks ON p2p."Check" = checks.id
    WHERE checks.peer = checked_peer
      AND checks.task = task_name
      AND p2p.state = 'Success'
    ORDER BY p2p.time DESC
    LIMIT 1;

    IF last_success_check IS NULL THEN
        RAISE EXCEPTION 'Невозможно запустить Verter: отсутствует успешная P2P-проверка.';
    END IF;

    IF verter_status = 'Start' THEN
        -- Убеждаемся, что автопроверка ещё не запускалась
        IF NOT EXISTS (
            SELECT 1 FROM verter
            WHERE "Check" = last_success_check
              AND state = 'Start'
        ) THEN
            INSERT INTO verter ("Check", state, time)
            VALUES (last_success_check, 'Start', verter_time);
            RAISE NOTICE 'Запущена автопроверка для сессии %', last_success_check;
        ELSE
            RAISE EXCEPTION 'Автопроверка уже инициирована для этой сессии.';
        END IF;
    ELSE
        -- Завершение автопроверки
        IF EXISTS (
            SELECT 1 FROM verter
            WHERE "Check" = last_success_check
              AND state = 'Start'
        ) THEN
            INSERT INTO verter ("Check", state, time)
            VALUES (last_success_check, verter_status, verter_time);
            RAISE NOTICE 'Автопроверка завершена. Результат: %', verter_status;
        ELSE
            RAISE EXCEPTION 'Невозможно завершить Verter: сессия не была начата.';
        END IF;
    END IF;
END;
$$ LANGUAGE plpgsql;


-- Триггерная функция для автоматического учёта вклада участников в рецензирование
-- Обновляет таблицу transferredpoints при каждой новой сессии (статус 'Start')
CREATE OR REPLACE FUNCTION update_transferred_points()
RETURNS TRIGGER AS $$
DECLARE
    checked_peer_name VARCHAR;
BEGIN
    -- Получаем имя проверяемого участника
    SELECT peer INTO checked_peer_name
    FROM checks
    WHERE id = NEW."Check";

    -- Только для начала новой сессии
    IF NEW.state = 'Start' THEN
        -- Проверяем наличие записи для данной пары
        IF EXISTS (
            SELECT 1 FROM transferredpoints
            WHERE checkingpeer = NEW.checkingpeer
              AND checkedpeer = checked_peer_name
        ) THEN
            UPDATE transferredpoints
            SET pointsamount = pointsamount + 1
            WHERE checkingpeer = NEW.checkingpeer
              AND checkedpeer = checked_peer_name;
            RAISE NOTICE 'Обновлён счёт помощи: % → %', NEW.checkingpeer, checked_peer_name;
        ELSE
            INSERT INTO transferredpoints (checkingpeer, checkedpeer, pointsamount)
            VALUES (NEW.checkingpeer, checked_peer_name, 1);
            RAISE NOTICE 'Новая запись о помощи: % → %', NEW.checkingpeer, checked_peer_name;
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Триггер, срабатывающий после добавления новой записи в P2P
CREATE OR REPLACE TRIGGER trg_update_points
AFTER INSERT ON p2p
FOR EACH ROW
EXECUTE FUNCTION update_transferred_points();


-- Триггерная функция для валидации начисления XP
-- Блокирует некорректные или необоснованные зачисления очков
CREATE OR REPLACE FUNCTION check_xp_before_insert()
RETURNS TRIGGER AS $$
DECLARE
    max_xp_allowed INTEGER;
    p2p_result check_status;
    verter_result check_status;
BEGIN
    -- Определяем максимальное количество XP за задание
    SELECT tasks.maxxp INTO max_xp_allowed
    FROM checks
    JOIN tasks ON checks.task = tasks.title
    WHERE checks.id = NEW."Check";

    -- Получаем итог P2P-рецензии
    SELECT state INTO p2p_result
    FROM p2p
    WHERE "Check" = NEW."Check" AND state IN ('Success', 'Failure')
    ORDER BY time DESC
    LIMIT 1;

    -- Получаем результат автопроверки, если она проводилась
    SELECT state INTO verter_result
    FROM verter
    WHERE "Check" = NEW."Check" AND state IN ('Success', 'Failure')
    ORDER BY time DESC
    LIMIT 1;

    -- Валидация 1: XP не должны превышать лимит задания
    IF NEW.xpamount > max_xp_allowed THEN
        RAISE EXCEPTION 'Превышен лимит XP. Максимум: %', max_xp_allowed;
    END IF;

    -- Валидация 2: P2P должен быть успешным
    IF p2p_result != 'Success' THEN
        RAISE EXCEPTION 'Невозможно начислить XP: P2P-проверка не пройдена. Статус: %', p2p_result;
    END IF;

    -- Валидация 3: если проводился Verter — он тоже должен быть успешен
    IF verter_result IS NOT NULL AND verter_result != 'Success' THEN
        RAISE EXCEPTION 'Невозможно начислить XP: автопроверка провалена. Статус: %', verter_result;
    END IF;

    -- Валидация 4: XP должны быть положительными
    IF NEW.xpamount <= 0 THEN
        RAISE EXCEPTION 'XP должно быть строго положительным числом.';
    END IF;

    RAISE NOTICE 'XP успешно валидированы и будут зачислены.';
    RETURN NEW;

EXCEPTION
    WHEN OTHERS THEN
        RAISE NOTICE 'Операция отклонена: %', SQLERRM;
        RETURN NULL;  -- Отмена вставки
END;
$$ LANGUAGE plpgsql;

-- Триггер, активирующийся перед вставкой в таблицу XP
CREATE OR REPLACE TRIGGER trg_check_xp
BEFORE INSERT ON xp
FOR EACH ROW
EXECUTE FUNCTION check_xp_before_insert();


-- Вспомогательная процедура для очистки последних тестовых записей
-- Позволяет быстро откатить экспериментальные данные
CREATE OR REPLACE PROCEDURE cleanup_test_data() AS $$
BEGIN
    DELETE FROM xp WHERE id > (SELECT COALESCE(MAX(id), 0) - 5 FROM xp);
    DELETE FROM verter WHERE id > (SELECT COALESCE(MAX(id), 0) - 5 FROM verter);
    DELETE FROM p2p WHERE id > (SELECT COALESCE(MAX(id), 0) - 5 FROM p2p);
    DELETE FROM checks WHERE id > (SELECT COALESCE(MAX(id), 0) - 5 FROM checks);
    DELETE FROM transferredpoints WHERE id > (SELECT COALESCE(MAX(id), 0) - 5 FROM transferredpoints);

    RAISE NOTICE 'Последние тестовые записи успешно удалены.';
END;
$$ LANGUAGE plpgsql;