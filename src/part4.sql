-- 1. Устранение временных таблиц — удаляем все объекты, в имени которых содержится 'temp'
CALL delete_tables_by_name('temp');

-- 2. Подсчёт количества функций, принимающих хотя бы один параметр
DO $$
DECLARE
    func_count INTEGER;
BEGIN
    CALL count_functions_with_params(func_count);
    RAISE NOTICE 'Обнаружено функций с параметрами: %', func_count;
END $$;

-- 3. Поиск упоминаний заданного термина в теле SQL-объектов (функций, процедур и т.д.)
BEGIN;
    CALL search_in_code('check', 'results');
    FETCH ALL IN results;  -- Извлекаем все совпадения
END;

-- 4. Обзор содержимого схемы: выводим список всех объектов или фильтруем по типу
CALL show_database_objects();           -- Полный список: таблицы, функции, триггеры и пр.
CALL show_database_objects('table');   -- Только таблицы