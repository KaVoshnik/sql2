-- Определяем список участников: каждый имеет уникальное имя и дату рождения
CREATE TABLE Peers (
    Nickname VARCHAR PRIMARY KEY,  -- Уникальный идентификатор участника
    Birthday DATE NOT NULL          -- Дата рождения – для поздравлений и аналитики
);

-- Добавляем десять участников в систему
INSERT INTO Peers (Nickname, Birthday)
VALUES 
    ('peer1', '1990-01-01'),
    ('peer2', '1990-01-02'),
    ('peer3', '1990-01-03'),
    ('peer4', '1990-01-04'),
    ('peer5', '1990-01-05'),
    ('peer6', '1990-01-06'),
    ('peer7', '1990-01-07'),
    ('peer8', '1990-01-08'),
    ('peer9', '1990-01-09'),
    ('peer10', '1990-01-10');

-- Структура заданий: каждое может зависеть от предыдущего (иерархия обучения)
CREATE TABLE Tasks (
    Title VARCHAR PRIMARY KEY,      -- Название модуля или задачи
    ParentTask VARCHAR,             -- Предшествующее задание (может отсутствовать)
    MaxXP INTEGER NOT NULL,         -- Максимально возможные очки за успешное выполнение
    FOREIGN KEY (ParentTask) REFERENCES Tasks(Title)  -- Обеспечиваем целостность дерева задач
);

-- Наполняем систему учебными модулями, построив цепочку зависимостей
INSERT INTO Tasks (Title, ParentTask, MaxXP)
VALUES
    ('C2_SimpleBashUtils', NULL, 250),
    ('C3_s21_string+', 'C2_SimpleBashUtils', 500),
    ('C4_s21_math', 'C2_SimpleBashUtils', 300),
    ('C5_s21_decimal', 'C4_s21_math', 350),
    ('SQL3_RetailAnalitycs v1.0', 'SQL2_Info21 v1.0', 600);

-- Тип-перечисление для отражения этапов проверки
CREATE TYPE check_status AS ENUM ('Start', 'Success', 'Failure');

-- Фиксируем каждую попытку отправки задачи на проверку
CREATE TABLE Checks (
    ID BIGINT PRIMARY KEY,
    Peer VARCHAR NOT NULL,          -- Автор попытки
    Task VARCHAR NOT NULL,          -- Какая задача проверяется
    Date DATE NOT NULL,             -- Дата сдачи
    FOREIGN KEY (Peer) REFERENCES Peers(Nickname),
    FOREIGN KEY (Task) REFERENCES Tasks(Title)
);

-- Данные о конкретных проверках участников
INSERT INTO Checks (ID, Peer, Task, Date)
VALUES
    (1, 'peer1', 'C2_SimpleBashUtils', '2023-03-01'),
    (2, 'peer1', 'C2_SimpleBashUtils', '2023-03-02'),
    (30, 'peer3', 'C8_3DViewer_v1.0', '2023-03-10');

-- Рецензирование между участниками: кто, кого и с каким результатом оценил
CREATE TABLE P2P (
    ID BIGINT PRIMARY KEY,
    "Check" BIGINT NOT NULL,        -- Ссылка на попытку из таблицы Checks
    CheckingPeer VARCHAR NOT NULL,  -- Рецензент
    State check_status NOT NULL,    -- Этап проверки: начало, успех или провал
    Time TIME NOT NULL,             -- Время события
    FOREIGN KEY ("Check") REFERENCES Checks(ID),
    FOREIGN KEY (CheckingPeer) REFERENCES Peers(Nickname)
);

-- Примеры рецензий: сначала старт, потом результат
INSERT INTO P2P (ID, "Check", CheckingPeer, State, Time)
VALUES
    (1, 1, 'peer2', 'Start', '09:00:00'),
    (2, 1, 'peer2', 'Failure', '10:00:00'),
    (3, 2, 'peer3', 'Start', '13:00:00'),
    (4, 2, 'peer3', 'Success', '14:00:00'),
    (58, 30, 'peer10', 'Success', '23:00:00');

-- Автоматическая верификация после успешной P2P-проверки
CREATE TABLE Verter (
    ID BIGINT PRIMARY KEY,
    "Check" BIGINT NOT NULL,        -- Та же попытка сдачи
    State check_status NOT NULL,    -- Результат автотеста
    Time TIME NOT NULL,             -- Время запуска
    FOREIGN KEY ("Check") REFERENCES Checks(ID)
);

-- Примеры работы автоматической системы проверки
INSERT INTO Verter (ID, "Check", State, Time)
VALUES
    (1, 2, 'Start', '13:01:00'),
    (2, 2, 'Success', '13:02:00'),
    (3, 3, 'Start', '23:01:00'),
    (4, 3, 'Success', '23:02:00'),
    (38, 30, 'Success', '23:02:00');

-- Система поощрения за помощь: за каждую проверку — баллы
CREATE TABLE TransferredPoints (
    ID BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    CheckingPeer VARCHAR NOT NULL,  -- Проверяющий
    CheckedPeer VARCHAR NOT NULL,   -- Проверяемый
    PointsAmount INTEGER NOT NULL,  -- Сколько раз один проверял другого
    FOREIGN KEY (CheckingPeer) REFERENCES Peers(Nickname),
    FOREIGN KEY (CheckedPeer) REFERENCES Peers(Nickname)
);

-- Подсчитываем итоговое количество переданных баллов на основе завершённых P2P-проверок
INSERT INTO TransferredPoints (CheckingPeer, CheckedPeer, PointsAmount)
SELECT 
    p.CheckingPeer, 
    c.Peer, 
    COUNT(*) 
FROM P2P p
JOIN Checks c ON c.ID = p."Check"
WHERE p.State != 'Start'
GROUP BY p.CheckingPeer, c.Peer;

-- Взаимные связи: считаем всех участников друзьями друг другу (без дублей)
CREATE TABLE Friends (
    ID BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    Peer1 VARCHAR NOT NULL,
    Peer2 VARCHAR NOT NULL,
    FOREIGN KEY (Peer1) REFERENCES Peers(Nickname),
    FOREIGN KEY (Peer2) REFERENCES Peers(Nickname)
);

-- Генерируем полную сеть дружбы: каждая пара встречается один раз
INSERT INTO Friends (Peer1, Peer2)
SELECT p1.Nickname, p2.Nickname
FROM Peers p1
CROSS JOIN Peers p2
WHERE p1.Nickname < p2.Nickname;

-- Механизм рекомендаций: участники могут советовать проверяющих
CREATE TABLE Recommendations (
    ID BIGINT PRIMARY KEY,
    Peer VARCHAR NOT NULL,            -- Тот, кто получает рекомендацию
    RecommendedPeer VARCHAR NOT NULL, -- Предложенный проверяющий
    FOREIGN KEY (Peer) REFERENCES Peers(Nickname),
    FOREIGN KEY (RecommendedPeer) REFERENCES Peers(Nickname)
);

-- Примеры рекомендаций, основанных на опыте взаимодействия
INSERT INTO Recommendations (ID, Peer, RecommendedPeer)
VALUES
    (1, 'peer1', 'peer2'),
    (2, 'peer1', 'peer3'),
    (10, 'peer9', 'peer6');

-- Фактически начисленный опыт: не всегда равен максимуму
CREATE TABLE XP (
    ID BIGINT PRIMARY KEY,
    "Check" BIGINT NOT NULL,        -- Ссылка на проверку
    XPAmount INTEGER NOT NULL,      -- Начисленные очки
    FOREIGN KEY ("Check") REFERENCES Checks(ID)
);

-- Данные о реальных баллах, полученных за сдачу задач
INSERT INTO XP (ID, "Check", XPAmount)
VALUES
    (1, 2, 240),
    (2, 3, 300),
    (22, 30, 750);

-- Логирование присутствия: когда участники заходят и покидают пространство
CREATE TABLE TimeTracking (
    ID BIGINT PRIMARY KEY,
    Peer VARCHAR NOT NULL,          -- Участник
    Date DATE NOT NULL,             -- Дата события
    Time TIME NOT NULL,             -- Точное время
    State BIGINT NOT NULL CHECK (State IN (1, 2)),  -- 1 = вход, 2 = выход
    FOREIGN KEY (Peer) REFERENCES Peers(Nickname)
);

-- Примеры фиксации посещений
INSERT INTO TimeTracking (ID, Peer, Date, Time, State)
VALUES
    (1, 'peer1', '2023-03-02', '08:00:00', 1),
    (2, 'peer1', '2023-03-02', '18:00:00', 2),
    (14, 'peer7', '2023-05-02', '23:50:00', 2);

-- Утилита экспорта: сохраняет любую таблицу в CSV-файл
CREATE OR REPLACE PROCEDURE export_data(
    tablename VARCHAR,
    path TEXT,
    separator CHAR
) AS $$
BEGIN
    EXECUTE format('COPY %I TO %L DELIMITER %L CSV HEADER', tablename, path, separator);
END;
$$ LANGUAGE plpgsql;

-- Утилита импорта: загружает данные из CSV-файла в указанную таблицу
CREATE OR REPLACE PROCEDURE import_data(
    tablename VARCHAR,
    path TEXT,
    separator CHAR
) AS $$
BEGIN
    EXECUTE format('COPY %I FROM %L DELIMITER %L CSV HEADER', tablename, path, separator);
END;
$$ LANGUAGE plpgsql;