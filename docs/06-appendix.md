# Приложение А. Диаграммы базы данных и архитектуры

![Участники, площадки и рассадка (ER-диаграмма)](img/er-seating.png)

![Бронирование и выдача билетов (ER-диаграмма)](img/er-booking.png)

![Платежи и возвраты (ER-диаграмма)](img/er-payments.png)

![Бизнес-процесс покупки билета (BP1)](img/bpmn-bp1.png)

![Бизнес-процесс возврата билета (BP2)](img/bpmn-bp2.png)

![Архитектура решения и развёртывание в Docker Compose](img/solution-1-tech.png)

# Приложение Б. Индивидуальный вклад участников команды

<!-- table: Распределение задач в команде -->

| Участник | Выполненные задачи | Основные артефакты |
| --- | --- | --- |
| Сылкин Илья Романович | Проектирование базовой схемы данных в 3НФ и ER-диаграмм (`001_initial.sql`, `002_booking.sql`, `006_seating_integrity.sql`), ограничения бронирования и рассадки, триггеры защиты рассадки и аудита (`audit_log`), базовые представления и `mv_monthly_revenue`, настройка прав роли `coursework_app`. Функции `publish_event`, `book_order`, `expire_orders` и тест конкурентного доступа (`test_booking.py`). Аутентификация JWT, афиша, CRUD черновиков и CSV-импорт (`auth.py`, `seating.py`, часть `main.py`). Нагрузочный генератор (`seed_scenarios.sql`) и исследование индексов `EXPLAIN (ANALYZE, BUFFERS)`. | `db/migrations/001`, `002`, `006`, `db/permissions.sql`, `db/seed_scenarios.sql`, `tools/benchmark.py`, `app/auth.py`, `app/seating.py`, `app/main.py` (афиша и черновики), `tests/test_booking.py` |
| Афромеев Илья Андреевич | Проектирование платёжно-возвратной части модели (ограничения `one_capture_per_order`, составные FK возвратов и триггер `ticket_issue_after_payment` в `001`), миграции с сохранением данных `003_refund_attempts.sql` и `004_money_flow.sql` (`ALTER TABLE`), перенос данных из ЛР 3 (`import_lab3.sql`). Атомарные функции оплаты, возвратов и отмены (`request_payment`, `record_authorization`, `record_capture`, `request_refund`, `register_refund`, `cancel_event`, `process_cancellation`), сервис платёжного эмулятора и тесты откатов и контрольных отчётов (`test_money.py`). Миграция `005_analytics.sql` (8 SQL-отчётов и индексы), API оплаты/отчётов (`reports.py`, часть `main.py`), веб-интерфейс и Docker Compose. | `db/migrations/003`–`005`, `db/import_lab3.sql`, `db/refresh_analytics.sql`, `app/money.py`, `app/payment_emulator.py`, `app/reports.py`, `app/main.py` (оплата, возвраты и отчёты), `app/static/`, `compose.yaml`, `tests/test_money.py` |
