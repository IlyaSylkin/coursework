-- Пример окружения для организатора. Приложение регистрирует его учётную запись.
\set ON_ERROR_STOP on
BEGIN;

INSERT INTO organizers (name, inn) VALUES ('Студия «Открытая сцена»', '7701234567')
ON CONFLICT (inn) DO NOTHING;

INSERT INTO organizer_members (organizer_id, user_id)
SELECT o.id, u.id FROM organizers o CROSS JOIN users u
WHERE o.inn = '7701234567' AND u.email = lower(:'organizer_email')
ON CONFLICT DO NOTHING;

SELECT EXISTS (
    SELECT FROM users u JOIN organizer_members m ON m.user_id = u.id
    JOIN organizers o ON o.id = m.organizer_id
    WHERE u.email = lower(:'organizer_email') AND o.inn = '7701234567'
) AS has_demo_organizer \gset
\if :has_demo_organizer
    SELECT 'Роль организатора выдана' AS result;
\else
    \echo 'Сначала зарегистрируйте указанный адрес в приложении.'
    \quit 3
\endif

INSERT INTO venues (name, city, latitude, longitude)
SELECT 'Открытая сцена', 'Москва', 55.755800, 37.617300
WHERE NOT EXISTS (SELECT 1 FROM venues WHERE name = 'Открытая сцена' AND city = 'Москва');

INSERT INTO venue_zones (venue_id, name)
SELECT id, 'Партер' FROM venues WHERE name = 'Открытая сцена' AND city = 'Москва'
ON CONFLICT DO NOTHING;

INSERT INTO seats (zone_id, row_no, seat_no)
SELECT z.id, r.row_no, s.seat_no
FROM venue_zones z JOIN venues v ON v.id = z.venue_id
CROSS JOIN generate_series(1, 4) r(row_no) CROSS JOIN generate_series(1, 12) s(seat_no)
WHERE v.name = 'Открытая сцена' AND v.city = 'Москва' AND z.name = 'Партер'
ON CONFLICT DO NOTHING;

COMMIT;
