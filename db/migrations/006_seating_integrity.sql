-- Разрешает правки только в черновике. Запрещает перенос зоны на другое событие и места в другую зону.
CREATE FUNCTION guard_event_layout() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    event_id_for_layout integer;
    event_status text;
BEGIN
    -- Для зоны берём мероприятие напрямую, для места находим его через зону.
    IF TG_TABLE_NAME = 'event_zones' THEN
        IF TG_OP = 'UPDATE' AND NEW.event_id <> OLD.event_id THEN
            RAISE EXCEPTION 'Зона принадлежит другому мероприятию' USING ERRCODE = '23514';
        END IF;
        event_id_for_layout := CASE WHEN TG_OP = 'DELETE' THEN OLD.event_id ELSE NEW.event_id END;
    ELSE
        IF TG_OP = 'UPDATE' AND NEW.event_zone_id <> OLD.event_zone_id THEN
            RAISE EXCEPTION 'Место принадлежит другой зоне' USING ERRCODE = '23514';
        END IF;
        SELECT z.event_id INTO event_id_for_layout FROM event_zones z
        WHERE z.id = CASE WHEN TG_OP = 'DELETE' THEN OLD.event_zone_id ELSE NEW.event_zone_id END;
    END IF;

    -- Блокируем событие, чтобы его не опубликовали между проверкой и правкой рассадки.
    SELECT status INTO event_status FROM events WHERE id = event_id_for_layout FOR UPDATE;
    IF FOUND AND event_status <> 'draft' THEN
        RAISE EXCEPTION 'Рассадку можно изменить в черновике' USING ERRCODE = '23514';
    END IF;
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER event_zone_draft_only BEFORE INSERT OR UPDATE OR DELETE ON event_zones
FOR EACH ROW EXECUTE FUNCTION guard_event_layout();
CREATE TRIGGER event_seat_draft_only BEFORE INSERT OR UPDATE OR DELETE ON event_seats
FOR EACH ROW EXECUTE FUNCTION guard_event_layout();

INSERT INTO schema_migrations (version) VALUES (6);
