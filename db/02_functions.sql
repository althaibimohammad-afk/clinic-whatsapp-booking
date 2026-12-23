-- Business rules. n8n calls these functions; the AI never touches dates or bookings directly.
SET client_min_messages = warning;

CREATE TYPE outbound AS (to_wa text, phone_number_id text, reply text);

CREATE FUNCTION cfg(k text) RETURNS text LANGUAGE sql STABLE AS
$$ SELECT value FROM settings WHERE key = k $$;

CREATE FUNCTION local_ts(t timestamptz) RETURNS timestamp LANGUAGE sql STABLE AS
$$ SELECT t AT TIME ZONE cfg('timezone') $$;

CREATE FUNCTION latin_digits(t text) RETURNS text LANGUAGE sql IMMUTABLE AS
$$ SELECT translate(t, '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789') $$;

CREATE FUNCTION normalize_phone(raw text) RETURNS text LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE p text := regexp_replace(latin_digits(coalesce(raw,'')), '[\s\-().]', '', 'g');
BEGIN
  p := regexp_replace(p, '^(\+|00)', '');
  IF p ~ '^07[789][0-9]{7}$' THEN p := '962' || substr(p, 2); END IF;
  IF p ~ '^9620' THEN p := '962' || substr(p, 5); END IF;
  IF p ~ '^962' THEN RETURN CASE WHEN p ~ '^9627[789][0-9]{7}$' THEN p END; END IF;
  RETURN CASE WHEN p ~ '^[1-9][0-9]{9,14}$' THEN p END;
END $$;

CREATE FUNCTION ar_when(t timestamptz) RETURNS text LANGUAGE sql STABLE AS $$
  SELECT (ARRAY['الأحد','الاثنين','الثلاثاء','الأربعاء','الخميس','الجمعة','السبت'])[extract(dow FROM l)::int + 1]
         || ' ' || to_char(l, 'FMDD/FMMM') || ' الساعة ' || to_char(l, 'FMHH12:MI')
         || CASE WHEN extract(hour FROM l) < 12 THEN ' صباحًا' WHEN extract(hour FROM l) = 12 THEN ' ظهرًا' ELSE ' مساءً' END
  FROM (SELECT local_ts(t) l) x
$$;

-- Dates and times coming from the AI: anything malformed becomes NULL instead of an error.
CREATE FUNCTION safe_date(t text) RETURNS date LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN IF t !~ '^\d{4}-\d{2}-\d{2}$' THEN RETURN NULL; END IF; RETURN t::date;
EXCEPTION WHEN OTHERS THEN RETURN NULL; END $$;
CREATE FUNCTION safe_time(t text) RETURNS time LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN IF t !~ '^\d{1,2}:\d{2}$' THEN RETURN NULL; END IF; RETURN t::time;
EXCEPTION WHEN OTHERS THEN RETURN NULL; END $$;

-- ---------------------------------------------------------------- availability
CREATE FUNCTION find_slots(p_service int, p_doctor int, p_from timestamptz, p_day date,
                           p_period text, p_time time, p_ignore int, p_limit int)
RETURNS TABLE (doctor_id int, starts_at timestamptz) LANGUAGE sql STABLE AS $$
  WITH svc AS (SELECT minutes * interval '1 min' AS dur FROM services WHERE id = p_service AND active),
  days AS (
    SELECT g::date AS day FROM generate_series(
      coalesce(p_day, local_ts(p_from)::date)::timestamp,
      coalesce(p_day, local_ts(now())::date + cfg('booking_horizon_days')::int)::timestamp, '1 day') g
  ),
  grid AS (
    SELECT d.id AS doctor_id, s.t AS lt, s.t AT TIME ZONE cfg('timezone') AS starts_at, svc.dur
    FROM svc CROSS JOIN days
    JOIN working_hours w ON w.weekday = extract(dow FROM days.day)
    JOIN doctors d ON d.id = w.doctor_id AND d.active
    JOIN doctor_services ds ON ds.doctor_id = d.id AND ds.service_id = p_service
    CROSS JOIN LATERAL generate_series(days.day + w.opens, days.day + w.closes - svc.dur, '30 min') s(t)
    WHERE (p_doctor IS NULL OR d.id = p_doctor)
      AND days.day <= local_ts(now())::date + cfg('booking_horizon_days')::int
      AND NOT EXISTS (SELECT 1 FROM closures c WHERE c.day = days.day
                      AND (c.doctor_id IS NULL OR c.doctor_id = d.id))
  ),
  free AS (
    SELECT DISTINCT ON (g.starts_at) g.doctor_id, g.starts_at, g.lt
    FROM grid g
    WHERE g.starts_at >= greatest(p_from, now() + cfg('min_notice_hours')::int * interval '1 hour')
      AND CASE p_period WHEN 'morning'   THEN g.lt::time <  '12:00'
                        WHEN 'afternoon' THEN g.lt::time >= '12:00' AND g.lt::time < '17:00'
                        WHEN 'evening'   THEN g.lt::time >= '17:00' ELSE true END
      AND NOT EXISTS (SELECT 1 FROM appointments a
                      WHERE a.doctor_id = g.doctor_id AND a.status IN ('booked','confirmed')
                        AND a.id IS DISTINCT FROM p_ignore
                        AND tstzrange(a.starts_at, a.ends_at) && tstzrange(g.starts_at, g.starts_at + g.dur))
    ORDER BY g.starts_at, g.doctor_id
  ),
  picked AS (
    SELECT * FROM free
    ORDER BY CASE WHEN p_time IS NOT NULL THEN lt::date END,
             CASE WHEN p_time IS NOT NULL THEN abs(extract(epoch FROM lt::time - p_time)) END,
             starts_at
    LIMIT p_limit
  )
  SELECT picked.doctor_id, picked.starts_at FROM picked ORDER BY picked.starts_at
$$;

-- Last line of defence: no path can store a past time or a time outside working hours.
CREATE FUNCTION check_appointment() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE s timestamp := local_ts(NEW.starts_at); e timestamp := local_ts(NEW.ends_at);
BEGIN
  IF NEW.status NOT IN ('booked','confirmed') THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND NEW.starts_at = OLD.starts_at AND NEW.ends_at = OLD.ends_at
     AND NEW.doctor_id = OLD.doctor_id AND OLD.status IN ('booked','confirmed','no_show') THEN RETURN NEW; END IF;
  IF NEW.starts_at <= now() THEN
    RAISE EXCEPTION 'appointment is in the past' USING ERRCODE = 'check_violation';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM working_hours w WHERE w.doctor_id = NEW.doctor_id
                 AND w.weekday = extract(dow FROM s) AND s::date = e::date
                 AND s::time >= w.opens AND e::time <= w.closes)
     OR EXISTS (SELECT 1 FROM closures c WHERE c.day = s::date
                AND (c.doctor_id IS NULL OR c.doctor_id = NEW.doctor_id)) THEN
    RAISE EXCEPTION 'outside working hours' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END $$;
CREATE TRIGGER appointments_check BEFORE INSERT OR UPDATE ON appointments
  FOR EACH ROW EXECUTE FUNCTION check_appointment();

-- ---------------------------------------------------------------- shared helpers
CREATE FUNCTION bot_reply(p_conv int, p_reply text, p_staff text DEFAULT NULL, p_kind text DEFAULT 'booking') RETURNS outbound
LANGUAGE plpgsql AS $$
DECLARE o outbound;
BEGIN
  IF p_reply IS NOT NULL THEN
    INSERT INTO messages (conversation_id, direction, author, body) VALUES (p_conv, 'out', 'bot', p_reply);
  END IF;
  IF p_staff IS NOT NULL THEN
    INSERT INTO staff_events (kind, conversation_id, body) VALUES (p_kind, p_conv, p_staff);
  END IF;
  SELECT p.phone, c.phone_number_id, p_reply INTO o
  FROM conversations c JOIN patients p ON p.id = c.patient_id WHERE c.id = p_conv;
  RETURN o;
END $$;

CREATE FUNCTION reason_label(r text) RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE r WHEN 'emergency' THEN 'حالة طارئة' WHEN 'complaint' THEN 'شكوى' WHEN 'medical' THEN 'سؤال طبي'
    WHEN 'human' THEN 'طلب موظفًا' WHEN 'media' THEN 'أرسل صورة أو ملفًا' WHEN 'ai_error' THEN 'تعذّر فهم الرسالة آليًا'
    WHEN 'no_faq' THEN 'سؤال بلا إجابة جاهزة' WHEN 'staff' THEN 'استلمها موظف' ELSE 'رسائل غير واضحة' END
$$;

CREATE FUNCTION do_handoff(p_conv int, p_reason text) RETURNS outbound LANGUAGE plpgsql AS $$
DECLARE v_reply text;
BEGIN
  v_reply := CASE p_reason
    WHEN 'emergency' THEN 'إذا في نزيف شديد أو صعوبة بالتنفس أو البلع، اتصل بالطوارئ فورًا على '
      || cfg('emergency_number') || ' أو توجّه لأقرب مستشفى. نبّهنا موظف العيادة الآن وبيتواصل معك.'
    WHEN 'complaint' THEN 'بنعتذر عن اللي صار معك. حوّلنا رسالتك لموظف العيادة وبيرد عليك هون.'
    WHEN 'medical' THEN 'هذا سؤال طبي وما بقدر أجاوبه كمساعد آلي. حوّلته لفريق العيادة وبيرد عليك هون.'
    ELSE 'حوّلت محادثتك لموظف العيادة وبيرد عليك هون.' END;
  UPDATE conversations SET mode = 'human', human_since = now(), context = '{}', unclear_count = 0 WHERE id = p_conv;
  INSERT INTO handoffs (conversation_id, reason) VALUES (p_conv, p_reason)
    ON CONFLICT (conversation_id) WHERE closed_at IS NULL DO UPDATE SET reason = CASE WHEN handoffs.reason = 'emergency' THEN handoffs.reason ELSE excluded.reason END;

  RETURN bot_reply(p_conv, v_reply, 'محادثة بتستنى رد: ' || (SELECT coalesce(p.name, '+' || p.phone) FROM conversations c JOIN patients p ON p.id = c.patient_id WHERE c.id = p_conv)
    || ' (' || reason_label(p_reason) || ')', CASE p_reason WHEN 'emergency' THEN 'emergency' ELSE 'handoff' END);
END $$;

-- ---------------------------------------------------------------- 1. every incoming WhatsApp message
CREATE FUNCTION intake_message(p_event jsonb)
RETURNS TABLE (message_id bigint, conversation_id int, to_wa text, phone_number_id text, body text,
               route text, reason text, ai_context text)
LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE m jsonb; v_phone text; v_name text; v_kind text; v_body text; v_pid int; v_conv conversations; v_mid bigint; v_word text;
BEGIN
  FOR m IN SELECT * FROM jsonb_array_elements(coalesce(p_event->'messages', '[]')) LOOP
    v_phone := regexp_replace(coalesce(m->>'from', ''), '\D', '', 'g');
    v_kind  := coalesce(m->>'type', 'unknown');
    CONTINUE WHEN v_kind IN ('reaction', 'system');
    IF v_phone !~ '^[0-9]{8,15}$' THEN
      INSERT INTO error_log (workflow, node, message)
      VALUES ('Clinic 01 - Inbox', 'Save Message', 'Message without a phone number: ' || coalesce(m->>'id', '?'));
      CONTINUE;
    END IF;
    v_name := nullif(left(trim(coalesce(p_event#>>'{contacts,0,profile,name}', '')), 80), '');
    v_body := left(trim(coalesce(m#>>'{text,body}', m#>>'{button,text}', m#>>'{interactive,button_reply,title}',
                                 m#>>'{interactive,list_reply,title}', '')), 1500);
    v_word := lower(trim(translate(v_body, 'أإآ"«».!', 'ااا')));

    INSERT INTO patients (phone, name) VALUES (v_phone, v_name)
      ON CONFLICT (phone) DO UPDATE SET name = coalesce(patients.name, excluded.name) RETURNING id INTO v_pid;
    INSERT INTO conversations (patient_id, phone_number_id)
      VALUES (v_pid, coalesce(p_event#>>'{metadata,phone_number_id}', cfg('phone_number_id')))
      ON CONFLICT (patient_id) DO UPDATE SET phone_number_id = excluded.phone_number_id RETURNING * INTO v_conv;

    v_mid := NULL;
    INSERT INTO messages (conversation_id, wa_message_id, direction, author, kind, body)
      VALUES (v_conv.id, m->>'id', 'in', 'patient', v_kind, coalesce(nullif(v_body, ''), '[' || v_kind || ']'))
      ON CONFLICT (wa_message_id) DO NOTHING RETURNING id INTO v_mid;
    CONTINUE WHEN v_mid IS NULL;                       -- Meta delivered the same message again

    UPDATE conversations SET last_inbound_at = now() WHERE id = v_conv.id;

    -- lead tracking: link a recent website lead, otherwise open a WhatsApp lead
    UPDATE leads SET status = 'contacted' WHERE phone = v_phone AND status = 'new';
    IF NOT EXISTS (SELECT 1 FROM leads WHERE phone = v_phone AND created_at > now() - interval '30 days') THEN
      INSERT INTO leads (source, phone, name, status) VALUES ('whatsapp', v_phone, v_name, 'contacted');
    END IF;

    -- a forgotten handoff must not silence the bot forever
    IF v_conv.mode = 'human' AND v_conv.human_since < now() - cfg('human_timeout_hours')::int * interval '1 hour' THEN
      UPDATE conversations SET mode = 'bot', human_since = NULL WHERE id = v_conv.id;
      UPDATE handoffs SET closed_at = now() WHERE handoffs.conversation_id = v_conv.id AND closed_at IS NULL;
      v_conv.mode := 'bot';
    END IF;

    message_id := v_mid; conversation_id := v_conv.id; to_wa := v_phone;
    phone_number_id := v_conv.phone_number_id; body := v_body;
    reason := NULL; ai_context := NULL;

    IF v_body ~* '(نزيف (شديد|قوي|ما بوقف|لا يتوقف)|(مش|ما|مو) (قادر|بقدر|عم بقدر) (اتنفس|أتنفس|ابلع|أبلع)|ضيق (في |ب)?(ال)?(تنفس|نفس)|can''?t breathe|severe bleeding|heavy bleeding)' THEN
      route := 'handoff'; reason := 'emergency';
    ELSIF v_conv.mode = 'human' THEN
      CONTINUE;                                        -- saved; staff see it on their desk, the bot stays silent
    ELSIF (SELECT count(*) FROM messages x WHERE x.conversation_id = v_conv.id AND x.direction = 'in'
           AND x.created_at > now() - interval '10 min') > cfg('max_messages_10min')::int THEN
      CONTINUE;                                        -- flood: saved, but no AI call and no reply
    ELSIF v_body = '' THEN
      route := 'handoff'; reason := 'media';
    ELSIF v_conv.context ? 'awaiting' AND latin_digits(v_body) ~ '^\s*[0-9]{1,2}\s*[.)]?\s*$' THEN
      route := 'booking';                              -- a plain number answers our own list: no AI needed
    ELSIF v_word IN ('موظف', 'staff') THEN              -- words the bot itself asks for also work without AI
      route := 'handoff'; reason := 'human';
    ELSIF v_word IN ('حجز', 'تاكيد', 'تغيير', 'تغيير الموعد', 'الغاء') THEN
      route := 'booking';
      reason := CASE v_word WHEN 'حجز' THEN 'book' WHEN 'تاكيد' THEN 'confirm' WHEN 'الغاء' THEN 'cancel' ELSE 'reschedule' END;
    ELSE
      route := 'ai';
      ai_context := 'Today: ' || to_char(local_ts(now()), 'YYYY-MM-DD, FMDay, HH24:MI')
        || E'\nServices (code = name): ' || (SELECT string_agg(code || ' = ' || name_ar, '; ' ORDER BY id) FROM services WHERE active)
        || E'\nDoctors (code = name): ' || (SELECT string_agg(code || ' = ' || name_ar, '; ' ORDER BY id) FROM doctors WHERE active)
        || E'\nFAQ keys (key = topic): ' || (SELECT string_agg(key || ' = ' || topic, '; ' ORDER BY key) FROM faqs)
        || E'\nCurrent flow: ' || coalesce(v_conv.context->>'flow', 'none')
        || E'\nWaiting for the patient to choose: ' || coalesce(v_conv.context->>'awaiting', 'nothing')
        || E'\nLast clinic message: ' || coalesce((SELECT left(x.body, 600) FROM messages x
             WHERE x.conversation_id = v_conv.id AND x.direction = 'out' ORDER BY x.id DESC LIMIT 1), 'none');
    END IF;
    RETURN NEXT;
  END LOOP;
END $$;

-- ---------------------------------------------------------------- 2. booking dialogue
CREATE FUNCTION offer_slots(p_conv int, ctx jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_day date := safe_date(ctx->>'date'); v_slots jsonb; v_list text; v_head text := ''; v_svc services;
        v_doc int := (ctx->>'doctor_id')::int; v_ign int := (ctx->>'appointment_id')::int;
        v_from timestamptz := greatest(now(), coalesce((ctx->>'after')::timestamptz, now()));
        v_period text := ctx->>'period'; v_time time := safe_time(ctx->>'time'); v_try int;
BEGIN
  SELECT * INTO v_svc FROM services WHERE id = (ctx->>'service_id')::int;
  IF v_day < local_ts(now())::date THEN v_day := NULL; END IF;
  IF v_day > local_ts(now())::date + cfg('booking_horizon_days')::int THEN
    v_head := 'الحجز متاح لغاية ' || cfg('booking_horizon_days') || E' يومًا من اليوم.\n'; v_day := NULL;
  END IF;
  FOR v_try IN 1..3 LOOP
    SELECT jsonb_agg(jsonb_build_object('doctor_id', s.doctor_id, 'starts_at', s.starts_at) ORDER BY s.starts_at),
           string_agg(s.n || '. ' || ar_when(s.starts_at) || ' — ' || d.name_ar, E'\n' ORDER BY s.starts_at)
      INTO v_slots, v_list
      FROM (SELECT f.*, row_number() OVER (ORDER BY f.starts_at) n
            FROM find_slots(v_svc.id, v_doc, v_from, v_day, v_period, v_time, v_ign, 5) f) s
      JOIN doctors d ON d.id = s.doctor_id;
    EXIT WHEN v_slots IS NOT NULL;
    IF v_day IS NOT NULL THEN                          -- nothing that day: nearest later times
      v_head := E'ما في وقت متاح باليوم المطلوب. أقرب الأوقات:\n';
      v_from := greatest(v_from, v_day::timestamp AT TIME ZONE cfg('timezone')); v_day := NULL;
    ELSE                                               -- nothing at all: drop the narrow wishes
      v_head := E'ما لقيت وقتًا مطابقًا تمامًا. المتاح:\n';
      v_period := NULL; v_time := NULL; v_doc := NULL; v_from := now();
    END IF;
  END LOOP;
  IF v_slots IS NULL THEN
    UPDATE conversations SET context = '{}' WHERE id = p_conv;
    RETURN 'للأسف ما في أوقات متاحة حاليًا لهذه الخدمة. اكتب "موظف" وبنحوّلك لفريق العيادة.';
  END IF;
  UPDATE conversations SET context = (ctx - 'after' - 'options') || jsonb_build_object('awaiting', 'slot', 'slots', v_slots)
   WHERE id = p_conv;
  RETURN v_head || v_svc.name_ar || ' (' || v_svc.minutes || E' دقيقة)\n\n' || v_list
         || E'\n\nاكتب رقم الوقت المناسب، أو اكتب يومًا آخر.';
END $$;

CREATE FUNCTION booking_step(p_message bigint, p_ai jsonb) RETURNS SETOF outbound LANGUAGE plpgsql AS $$
DECLARE
  c conversations; ctx jsonb; v_body text; v_flow text; v_n int; v_reply text; v_opt jsonb; v_list text;
  v_svc services; v_appt appointments; v_slot jsonb; v_id int; v_new boolean := false; v_name text;
BEGIN
  SELECT m.body INTO v_body FROM messages m WHERE m.id = p_message;
  SELECT cv.* INTO c FROM conversations cv JOIN messages m ON m.conversation_id = cv.id WHERE m.id = p_message FOR UPDATE OF cv;
  UPDATE conversations SET unclear_count = 0 WHERE id = c.id;
  SELECT name INTO v_name FROM patients WHERE id = c.patient_id;
  ctx := c.context; p_ai := coalesce(p_ai, '{}');

  v_flow := coalesce(nullif(p_ai->>'intent', ''), ctx->>'flow', 'book');
  IF v_flow = 'book' AND ctx->>'flow' = 'reschedule' AND coalesce(p_ai->>'service', '') = '' THEN v_flow := 'reschedule'; END IF;
  IF v_flow IS DISTINCT FROM ctx->>'flow' THEN ctx := jsonb_build_object('flow', v_flow); END IF;

  v_n := substring(latin_digits(coalesce(nullif(p_ai->>'choice', ''), CASE WHEN p_ai = '{}' THEN v_body END, '')) FROM '[0-9]{1,2}')::int;

  -- confirm attendance ------------------------------------------------------
  IF v_flow = 'confirm' THEN
    UPDATE appointments SET status = 'confirmed' WHERE id = (SELECT id FROM appointments
      WHERE patient_id = c.patient_id AND status IN ('booked','confirmed') AND starts_at > now() ORDER BY starts_at LIMIT 1)
      RETURNING * INTO v_appt;
    UPDATE conversations SET context = '{}' WHERE id = c.id;
    v_reply := CASE WHEN v_appt.id IS NULL THEN 'ما لقيت موعدًا قادمًا باسمك. اكتب "حجز" لعمل موعد جديد.'
                    ELSE 'تم تأكيد حضورك ✅ ' || ar_when(v_appt.starts_at) || '. بنستناك!' END;
    RETURN NEXT bot_reply(c.id, v_reply); RETURN;
  END IF;

  -- cancel / reschedule: which appointment? ----------------------------------
  IF v_flow IN ('cancel', 'reschedule') AND NOT ctx ? 'appointment_id' THEN
    IF ctx->>'awaiting' = 'appointment' AND v_n BETWEEN 1 AND jsonb_array_length(ctx->'options') THEN
      ctx := (ctx - 'awaiting' - 'options') || jsonb_build_object('appointment_id', ctx->'options'->(v_n - 1));
      v_n := NULL;
    ELSE
      SELECT jsonb_agg(x.id ORDER BY x.n), string_agg(x.n || '. ' || x.label, E'\n' ORDER BY x.n) INTO v_opt, v_list
        FROM (SELECT a.id, row_number() OVER (ORDER BY a.starts_at) n, s.name_ar || ' — ' || ar_when(a.starts_at) label
              FROM appointments a JOIN services s ON s.id = a.service_id
              WHERE a.patient_id = c.patient_id AND a.status IN ('booked','confirmed') AND a.starts_at > now()
              ORDER BY a.starts_at LIMIT 9) x;
      IF v_opt IS NULL THEN
        UPDATE conversations SET context = '{}' WHERE id = c.id;
        RETURN NEXT bot_reply(c.id, 'ما لقيت موعدًا قادمًا باسمك. اكتب "حجز" لعمل موعد جديد.'); RETURN;
      ELSIF v_flow = 'reschedule' AND jsonb_array_length(v_opt) = 1 THEN
        ctx := ctx || jsonb_build_object('appointment_id', v_opt->0);
      ELSE
        UPDATE conversations SET context = ctx || jsonb_build_object('awaiting', 'appointment', 'options', v_opt) WHERE id = c.id;
        RETURN NEXT bot_reply(c.id, CASE v_flow WHEN 'cancel' THEN E'أي موعد بدك تلغي؟\n\n' ELSE E'أي موعد بدك تغيّر؟\n\n' END
          || v_list || E'\n\nاكتب الرقم للتأكيد.'); RETURN;
      END IF;
    END IF;
  END IF;

  IF v_flow = 'cancel' THEN
    UPDATE appointments SET status = 'cancelled' WHERE id = (ctx->>'appointment_id')::int AND patient_id = c.patient_id
      AND status IN ('booked','confirmed') AND starts_at > now() RETURNING * INTO v_appt;
    UPDATE conversations SET context = '{}' WHERE id = c.id;
    v_reply := CASE WHEN v_appt.id IS NULL THEN 'هذا الموعد مش متاح للإلغاء. اكتب "موظف" إذا بدك مساعدة.'
                    ELSE 'تم إلغاء موعدك يوم ' || ar_when(v_appt.starts_at) || '. اكتب "حجز" وقت ما بدك موعد جديد.' END;
    RETURN NEXT bot_reply(c.id, v_reply,
      CASE WHEN v_appt.id IS NOT NULL THEN 'إلغاء موعد #' || v_appt.id || ' — ' || coalesce(v_name, '') || ' — ' || ar_when(v_appt.starts_at) END);
    RETURN;
  END IF;

  IF v_flow = 'reschedule' AND NOT ctx ? 'service_id' THEN
    SELECT * INTO v_appt FROM appointments WHERE id = (ctx->>'appointment_id')::int AND patient_id = c.patient_id;
    ctx := ctx || jsonb_build_object('service_id', v_appt.service_id, 'doctor_id', v_appt.doctor_id);
  END IF;

  -- service -------------------------------------------------------------------
  IF ctx->>'awaiting' = 'service' AND v_n BETWEEN 1 AND jsonb_array_length(ctx->'options') THEN
    ctx := (ctx - 'awaiting' - 'options') || jsonb_build_object('service_id', ctx->'options'->(v_n - 1)); v_n := NULL;
  END IF;
  IF v_flow = 'book' AND coalesce(p_ai->>'service', '') <> '' THEN
    SELECT * INTO v_svc FROM services WHERE code = p_ai->>'service' AND active;
    IF v_svc.id IS NOT NULL AND v_svc.id::text IS DISTINCT FROM ctx->>'service_id' THEN
      ctx := (ctx - 'doctor_id') || jsonb_build_object('service_id', v_svc.id); v_new := true;
    END IF;
  END IF;

  -- wishes: doctor, day, time ---------------------------------------------------
  SELECT d.id INTO v_id FROM doctors d WHERE d.code = p_ai->>'doctor' AND d.active;
  IF v_id IS NOT NULL THEN ctx := ctx || jsonb_build_object('doctor_id', v_id); v_new := true; END IF;
  IF safe_date(p_ai->>'date') IS NOT NULL THEN
    ctx := (ctx - 'period' - 'time') || jsonb_build_object('date', p_ai->>'date'); v_new := true; END IF;
  IF p_ai->>'period' IN ('morning','afternoon','evening') THEN
    ctx := (ctx - 'time') || jsonb_build_object('period', p_ai->>'period'); v_new := true; END IF;
  IF safe_time(p_ai->>'time') IS NOT NULL THEN
    ctx := (ctx - 'period') || jsonb_build_object('time', p_ai->>'time'); v_new := true; END IF;

  IF NOT ctx ? 'service_id' THEN
    SELECT jsonb_agg(x.id ORDER BY x.n), string_agg(x.n || '. ' || x.name_ar || ' — ' || to_char(x.price_jod, 'FM999990') || ' دينار', E'\n' ORDER BY x.n)
      INTO v_opt, v_list FROM (SELECT s.*, row_number() OVER (ORDER BY s.id) n FROM services s WHERE s.active) x;
    UPDATE conversations SET context = ctx || jsonb_build_object('awaiting', 'service', 'options', v_opt) WHERE id = c.id;
    RETURN NEXT bot_reply(c.id, E'أهلًا! شو الخدمة اللي بدك تحجزها؟\n\n' || v_list || E'\n\nاكتب الرقم.'); RETURN;
  END IF;

  -- the patient picked one of the offered times ---------------------------------
  IF ctx->>'awaiting' = 'slot' AND v_n IS NOT NULL AND NOT v_new THEN
    v_slot := ctx->'slots'->(v_n - 1);
    IF v_n < 1 OR v_slot IS NULL THEN
      RETURN NEXT bot_reply(c.id, 'اختار رقمًا من 1 إلى ' || jsonb_array_length(ctx->'slots') || '، أو اكتب يومًا آخر.'); RETURN;
    END IF;
    SELECT * INTO v_svc FROM services WHERE id = (ctx->>'service_id')::int;
    BEGIN
      IF (v_slot->>'starts_at')::timestamptz < now() + cfg('min_notice_hours')::int * interval '1 hour' THEN
        RAISE EXCEPTION 'too soon' USING ERRCODE = 'check_violation';
      END IF;
      IF v_flow = 'reschedule' THEN
        UPDATE appointments SET doctor_id = (v_slot->>'doctor_id')::int, starts_at = (v_slot->>'starts_at')::timestamptz,
               ends_at = (v_slot->>'starts_at')::timestamptz + v_svc.minutes * interval '1 min', status = 'booked', scheduled_at = now()
         WHERE id = (ctx->>'appointment_id')::int AND patient_id = c.patient_id AND status IN ('booked','confirmed')
         RETURNING * INTO v_appt;
      ELSE
        INSERT INTO appointments (patient_id, doctor_id, service_id, starts_at, ends_at)
        VALUES (c.patient_id, (v_slot->>'doctor_id')::int, v_svc.id, (v_slot->>'starts_at')::timestamptz,
                (v_slot->>'starts_at')::timestamptz + v_svc.minutes * interval '1 min') RETURNING * INTO v_appt;
      END IF;
    EXCEPTION
      WHEN exclusion_violation THEN
        IF EXISTS (SELECT 1 FROM appointments a WHERE a.patient_id = c.patient_id AND a.status IN ('booked','confirmed')
                   AND a.id IS DISTINCT FROM (ctx->>'appointment_id')::int
                   AND tstzrange(a.starts_at, a.ends_at) && tstzrange((v_slot->>'starts_at')::timestamptz,
                       (v_slot->>'starts_at')::timestamptz + v_svc.minutes * interval '1 min')) THEN
          RETURN NEXT bot_reply(c.id, 'عندك موعد ثاني بنفس الوقت. اختار رقمًا آخر، أو اكتب "تغيير الموعد".'); RETURN;
        END IF;
        RETURN NEXT bot_reply(c.id, E'هذا الوقت انحجز قبل لحظات. هاي الأوقات المتاحة الآن:\n\n' || offer_slots(c.id, ctx)); RETURN;
      WHEN check_violation THEN
        RETURN NEXT bot_reply(c.id, E'هذا الوقت ما عاد متاحًا. هاي الأوقات المتاحة الآن:\n\n' || offer_slots(c.id, ctx)); RETURN;
    END;
    UPDATE conversations SET context = '{}' WHERE id = c.id;
    IF v_appt.id IS NULL THEN
      RETURN NEXT bot_reply(c.id, 'هذا الموعد ما عاد موجودًا. اكتب "حجز" لعمل موعد جديد.'); RETURN;
    END IF;
    UPDATE leads SET status = 'booked', service_id = v_svc.id WHERE id = (SELECT l.id FROM leads l JOIN patients p ON p.phone = l.phone
      WHERE p.id = c.patient_id AND l.status <> 'booked' ORDER BY l.created_at DESC LIMIT 1);
    v_list := v_svc.name_ar || E'\n' || ar_when(v_appt.starts_at) || E'\n' || (SELECT name_ar FROM doctors WHERE id = v_appt.doctor_id);
    RETURN NEXT bot_reply(c.id,
      CASE v_flow WHEN 'reschedule' THEN 'تم تغيير موعدك ✅' ELSE 'تم الحجز ✅' END || E'\n\n' || v_list || E'\n' || cfg('clinic_address')
        || E'\n\nرقم الموعد: ' || v_appt.id || E'\nللتغيير أو الإلغاء، اكتبلنا هون.',
      CASE v_flow WHEN 'reschedule' THEN 'تغيير موعد #' ELSE 'حجز جديد #' END || v_appt.id || ' — ' || coalesce(v_name, '') || E'\n' || v_list);
    RETURN;
  END IF;

  -- "any other times?" without a new wish: continue after the last time shown
  IF ctx->>'awaiting' = 'slot' AND NOT v_new THEN
    ctx := (ctx - 'date' - 'time') || jsonb_build_object('after', (ctx->'slots'->-1->>'starts_at')::timestamptz + interval '1 min');
  END IF;
  RETURN NEXT bot_reply(c.id, offer_slots(c.id, ctx));
END $$;

-- ---------------------------------------------------------------- 3. questions: stored answers only
CREATE FUNCTION answer_question(p_message bigint, p_ai jsonb) RETURNS SETOF outbound LANGUAGE plpgsql AS $$
DECLARE c conversations; v_answer text; v_tail text := '';
BEGIN
  SELECT cv.* INTO c FROM conversations cv JOIN messages m ON m.conversation_id = cv.id WHERE m.id = p_message FOR UPDATE OF cv;
  IF p_ai->>'intent' = 'greeting' THEN
    UPDATE conversations SET unclear_count = 0 WHERE id = c.id;
    RETURN NEXT bot_reply(c.id, 'أهلًا وسهلًا في ' || cfg('clinic_name') || E' 👋\nأنا المساعد الآلي. بقدر أساعدك في:\n\n'
      || E'• حجز موعد\n• تغيير أو إلغاء موعد\n• الأسعار والدوام والعنوان\n\nاكتب طلبك، أو اكتب "موظف" للتحدث مع شخص.'); RETURN;
  END IF;
  IF p_ai->>'intent' = 'question' THEN
    IF p_ai->>'faq_key' = 'prices' THEN
      SELECT E'أسعار الخدمات:\n\n' || string_agg('• ' || name_ar || ': ' || to_char(price_jod, 'FM999990') || ' دينار', E'\n' ORDER BY id)
        INTO v_answer FROM services WHERE active;
    ELSE
      SELECT answer_ar INTO v_answer FROM faqs WHERE key = p_ai->>'faq_key';
    END IF;
    IF v_answer IS NULL THEN RETURN NEXT do_handoff(c.id, 'no_faq'); RETURN; END IF;
    UPDATE conversations SET unclear_count = 0 WHERE id = c.id;
    v_tail := CASE WHEN c.context ? 'awaiting' THEN E'\n\nوبخصوص حجزك: اكتب الرقم المناسب من القائمة السابقة.'
                   ELSE E'\n\nبدك تحجز موعد؟ اكتب "حجز".' END;
    RETURN NEXT bot_reply(c.id, v_answer || v_tail); RETURN;
  END IF;
  -- unclear: ask once, then hand over to a person
  IF c.unclear_count >= 1 THEN RETURN NEXT do_handoff(c.id, 'unclear'); RETURN; END IF;
  UPDATE conversations SET unclear_count = unclear_count + 1 WHERE id = c.id;
  RETURN NEXT bot_reply(c.id, 'ما فهمت عليك تمامًا. بدك تحجز موعد، تغيّر موعد، أو عندك سؤال؟ واكتب "موظف" إذا بدك تحكي مع شخص.');
END $$;

-- ---------------------------------------------------------------- 4. handoff
CREATE FUNCTION open_handoff(p_message bigint, p_reason text) RETURNS SETOF outbound LANGUAGE plpgsql AS $$
DECLARE v_conv int;
BEGIN
  SELECT cv.id INTO v_conv FROM conversations cv JOIN messages m ON m.conversation_id = cv.id WHERE m.id = p_message FOR UPDATE OF cv;
  RETURN NEXT do_handoff(v_conv, p_reason);
END $$;

-- ---------------------------------------------------------------- 6. website form
CREATE FUNCTION submit_lead(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE v_phone text := normalize_phone(p->>'phone'); v_name text := left(trim(regexp_replace(coalesce(p->>'name', ''), '\s+', ' ', 'g')), 80);
        v_svc services; v_err jsonb := '{}'; v_text text; v_url text;
BEGIN
  IF coalesce(p->>'website', '') <> '' THEN RETURN '{"ok":true}'; END IF;   -- hidden field: only bots fill it
  SELECT * INTO v_svc FROM services WHERE code = p->>'service' AND active;
  IF length(v_name) < 2 THEN v_err := v_err || '{"name":"اكتب اسمك الكامل"}'; END IF;
  IF v_phone IS NULL THEN v_err := v_err || '{"phone":"اكتب رقمًا صحيحًا مثل 0791234567"}'; END IF;
  IF v_svc.id IS NULL THEN v_err := v_err || '{"service":"اختر الخدمة"}'; END IF;
  IF v_err <> '{}' THEN RETURN jsonb_build_object('ok', false, 'errors', v_err); END IF;
  PERFORM pg_advisory_xact_lock(hashtext(v_phone));
  IF NOT EXISTS (SELECT 1 FROM leads WHERE phone = v_phone AND service_id = v_svc.id AND created_at > now() - interval '24 hours') THEN
    IF (SELECT count(*) FROM leads WHERE source = 'website' AND created_at > now() - interval '1 hour') >= cfg('max_web_leads_hour')::int THEN
      RETURN '{"ok":false,"errors":{"form":"في ضغط على النموذج حاليًا. تواصل معنا مباشرة على واتساب."}}';
    END IF;
    INSERT INTO leads (source, phone, name, service_id, note) VALUES ('website', v_phone, v_name, v_svc.id, left(p->>'note', 500));
  END IF;
  v_text := 'مرحبا، أنا ' || v_name || '. بدي أحجز ' || v_svc.name_ar;
  SELECT 'https://wa.me/' || cfg('clinic_whatsapp') || '?text=' || string_agg(
           CASE WHEN ascii(ch) < 128 AND ch ~ '[A-Za-z0-9]' THEN ch
                ELSE regexp_replace(upper(encode(convert_to(ch, 'UTF8'), 'hex')), '(..)', '%\1', 'g') END, '' ORDER BY i)
    INTO v_url FROM regexp_split_to_table(v_text, '') WITH ORDINALITY t(ch, i);
  RETURN jsonb_build_object('ok', true, 'whatsapp_url', v_url);
END $$;

-- ---------------------------------------------------------------- 7. reminders
CREATE FUNCTION claim_due_reminders()
RETURNS TABLE (reminder_id int, to_wa text, phone_number_id text, template text, patient text, service text, when_text text, doctor text)
LANGUAGE sql AS $$
  WITH claimed AS (
    INSERT INTO reminders (appointment_id, for_time)
    SELECT a.id, a.starts_at FROM appointments a
    WHERE a.status IN ('booked','confirmed')
      AND a.starts_at BETWEEN now() + interval '2 hours' AND now() + cfg('reminder_hours')::int * interval '1 hour'
      AND a.scheduled_at <= a.starts_at - cfg('reminder_hours')::int * interval '1 hour'  -- booked last minute: no reminder
    ON CONFLICT (appointment_id, for_time) DO UPDATE
      SET status = 'sending', attempts = reminders.attempts + 1, updated_at = now()
      WHERE reminders.status = 'failed' AND reminders.attempts < 3                        -- never resend a sent one
    RETURNING id, appointment_id
  )
  SELECT r.id, p.phone, coalesce(c.phone_number_id, cfg('phone_number_id')), cfg('reminder_template'),
         coalesce(p.name, 'عزيزنا المراجع'), s.name_ar, ar_when(a.starts_at), d.name_ar
  FROM claimed r JOIN appointments a ON a.id = r.appointment_id JOIN patients p ON p.id = a.patient_id
  JOIN services s ON s.id = a.service_id JOIN doctors d ON d.id = a.doctor_id LEFT JOIN conversations c ON c.patient_id = p.id
$$;

CREATE FUNCTION finish_reminder(p_id int, p_error text) RETURNS void LANGUAGE sql AS $$
  UPDATE reminders SET status = CASE WHEN p_error IS NULL THEN 'sent' ELSE 'failed' END, last_error = left(p_error, 500), updated_at = now()
   WHERE id = p_id;
  INSERT INTO messages (conversation_id, direction, author, kind, body)
  SELECT c.id, 'out', 'bot', 'template', 'تذكير بموعدك ' || ar_when(a.starts_at) || '. اكتب "تأكيد" أو "تغيير" أو "إلغاء".'
  FROM reminders r JOIN appointments a ON a.id = r.appointment_id JOIN conversations c ON c.patient_id = a.patient_id
  WHERE r.id = p_id AND p_error IS NULL;
$$;

-- ---------------------------------------------------------------- 8. errors
CREATE FUNCTION log_error(p_workflow text, p_node text, p_message text, p_execution text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM error_log WHERE workflow IS NOT DISTINCT FROM p_workflow AND node IS NOT DISTINCT FROM p_node
                 AND created_at > now() - interval '10 min') THEN      -- every error is logged, but announced once
    INSERT INTO staff_events (kind, body) VALUES ('error', 'خطأ تقني: ' || coalesce(p_workflow, '?') || ' / ' || coalesce(p_node, '?'));
  END IF;
  INSERT INTO error_log (workflow, node, message, execution_id) VALUES (p_workflow, p_node, left(p_message, 1000), p_execution);
END $$;

-- ---------------------------------------------------------------- 9. staff desk
CREATE FUNCTION week_stats() RETURNS jsonb LANGUAGE sql STABLE AS $$
  WITH f AS (SELECT now() - interval '7 days' AS t)
  SELECT jsonb_build_object(
    'leads', (SELECT count(*) FROM leads, f WHERE created_at > t),
    'leads_web', (SELECT count(*) FROM leads, f WHERE created_at > t AND source = 'website'),
    'leads_booked', (SELECT count(*) FROM leads, f WHERE created_at > t AND status = 'booked'),
    'booked', (SELECT count(*) FROM appointments, f WHERE created_at > t),
    'cancelled', (SELECT count(*) FROM appointments, f WHERE created_at > t AND status = 'cancelled'),
    'due', (SELECT count(*) FROM appointments, f WHERE status <> 'cancelled' AND starts_at > t AND starts_at <= now()),
    'missed', (SELECT count(*) FROM appointments, f WHERE status = 'no_show' AND starts_at > t AND starts_at <= now()),
    'next7', (SELECT count(*) FROM appointments WHERE status IN ('booked','confirmed') AND starts_at > now() AND starts_at < now() + interval '7 days'),
    'handoffs', (SELECT count(*) FROM handoffs, f WHERE opened_at > t),
    'errors', (SELECT count(*) FROM error_log, f WHERE created_at > t),
    'reminders_failed', (SELECT count(*) FROM reminders, f WHERE status <> 'sent' AND updated_at > t AND updated_at < now() - interval '1 hour'),
    'top', (SELECT coalesce(jsonb_agg(jsonb_build_object('name', name_ar, 'n', n) ORDER BY n DESC), '[]') FROM
              (SELECT s.name_ar, count(*) n FROM appointments a JOIN services s ON s.id = a.service_id, f WHERE a.created_at > t AND a.status <> 'cancelled' GROUP BY 1) x))
$$;

CREATE FUNCTION desk_reply(code int, body jsonb, send jsonb DEFAULT NULL) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
$$ SELECT jsonb_build_object('code', code, 'body', body, 'send', send) $$;
CREATE FUNCTION desk_error(code int, msg text) RETURNS jsonb LANGUAGE sql IMMUTABLE AS
$$ SELECT desk_reply(code, jsonb_build_object('error', msg)) $$;

-- One entry point for the staff page. Everything except status, setup and login needs a valid session.
CREATE FUNCTION desk_api(p jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
  v_action text := p->>'action'; v_hash text := encode(digest(coalesce(p->>'token', ''), 'sha256'), 'hex');
  v_token text; v_pw text := coalesce(p->>'password', ''); v_id int; v_conv conversations; v_day date; v_text text; v_out jsonb;
BEGIN
  IF v_action = 'status' THEN
    RETURN desk_reply(200, jsonb_build_object('configured', cfg('staff_password') IS NOT NULL, 'clinic', cfg('clinic_name')));
  ELSIF v_action IN ('setup', 'login') THEN
    PERFORM pg_advisory_xact_lock(8090);
    IF v_action = 'setup' THEN
      IF cfg('staff_password') IS NOT NULL THEN RETURN desk_error(409, 'كلمة السر موجودة من قبل. سجّل دخولك.'); END IF;
      IF v_pw !~ '^[0-9a-f]{64}$' THEN RETURN desk_error(422, 'اختر كلمة سر من 8 خانات على الأقل.'); END IF;   -- the page sends a SHA-256, never the password itself
      INSERT INTO settings (key, value, note) VALUES ('staff_password', crypt(v_pw, gen_salt('bf', 10)), 'Hash. Delete this row to set a new password');
    ELSE
      IF (SELECT count(*) FROM staff_login_failures WHERE at > now() - interval '10 min') >= 5 THEN
        RETURN desk_error(429, 'محاولات كثيرة. استنى 10 دقائق وجرّب مرة ثانية.');
      END IF;
      IF cfg('staff_password') IS NULL OR crypt(v_pw, cfg('staff_password')) <> cfg('staff_password') THEN
        INSERT INTO staff_login_failures DEFAULT VALUES;
        RETURN desk_error(401, 'كلمة السر غير صحيحة.');
      END IF;
      DELETE FROM staff_login_failures;
    END IF;
    v_token := encode(gen_random_bytes(32), 'hex');
    DELETE FROM staff_sessions WHERE expires_at < now();
    INSERT INTO staff_sessions VALUES (encode(digest(v_token, 'sha256'), 'hex'), now() + interval '12 hours');
    RETURN desk_reply(200, jsonb_build_object('token', v_token));
  END IF;

  IF NOT EXISTS (SELECT 1 FROM staff_sessions WHERE token_hash = v_hash AND expires_at > now()) THEN
    RETURN desk_error(401, 'انتهت الجلسة. سجّل دخولك مرة ثانية.');
  END IF;
  v_id := CASE WHEN p->>'id' ~ '^[0-9]{1,9}$' THEN (p->>'id')::int END;

  IF v_action = 'logout' THEN
    DELETE FROM staff_sessions WHERE token_hash = v_hash;
    RETURN desk_reply(200, '{"ok":true}');

  ELSIF v_action = 'overview' THEN
    SELECT jsonb_build_object('clinic', cfg('clinic_name'),
      'conversations', (SELECT coalesce(jsonb_agg(to_jsonb(x) ORDER BY x.waiting DESC, x.emergency DESC, x.last_at DESC), '[]') FROM (
        SELECT c.id, coalesce(pt.name, '+' || pt.phone) AS name, c.mode, h.reason, reason_label(h.reason) AS reason_label,
               coalesce(h.reason = 'emergency', false) AS emergency, left(m.body, 90) AS last, m.author AS last_author, t.last_at,
               (c.mode = 'human' AND NOT EXISTS (SELECT 1 FROM messages s WHERE s.conversation_id = c.id AND s.author = 'staff'
                  AND s.id > (SELECT max(i.id) FROM messages i WHERE i.conversation_id = c.id AND i.direction = 'in'))) AS waiting,
               (SELECT count(*) FROM messages u WHERE u.conversation_id = c.id AND u.direction = 'in' AND c.mode = 'human'
                  AND u.created_at > coalesce(c.staff_read_at, '-infinity')) AS unread
        FROM conversations c JOIN patients pt ON pt.id = c.patient_id
        JOIN LATERAL (SELECT * FROM messages mm WHERE mm.conversation_id = c.id 
                           ORDER BY (c.mode = 'human' AND mm.author = 'bot'), mm.id DESC LIMIT 1) m ON true   -- waiting chats show what the patient wrote
        JOIN LATERAL (SELECT max(created_at) AS last_at FROM messages mm WHERE mm.conversation_id = c.id) t ON true
        LEFT JOIN handoffs h ON h.conversation_id = c.id AND h.closed_at IS NULL
        ORDER BY (c.mode = 'human') DESC, t.last_at DESC LIMIT 60) x),
      'events', (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.id DESC), '[]') FROM
        (SELECT id, kind, conversation_id, body, created_at FROM staff_events ORDER BY id DESC LIMIT 25) e)) INTO v_out;
    RETURN desk_reply(200, v_out);

  ELSIF v_action = 'day' THEN
    v_day := coalesce(safe_date(p->>'date'), local_ts(now())::date);
    SELECT jsonb_build_object('date', v_day, 'today', local_ts(now())::date, 'appointments', coalesce(jsonb_agg(jsonb_build_object(
        'id', a.id, 'time', to_char(local_ts(a.starts_at), 'HH24:MI'), 'end', to_char(local_ts(a.ends_at), 'HH24:MI'), 'name', coalesce(pt.name, '+' || pt.phone),
        'phone', pt.phone, 'service', s.name_ar, 'doctor', d.name_ar, 'status', a.status, 'past', a.starts_at < now(), 'conversation_id', c.id) ORDER BY a.starts_at, d.id), '[]')) INTO v_out
      FROM appointments a JOIN patients pt ON pt.id = a.patient_id JOIN services s ON s.id = a.service_id JOIN doctors d ON d.id = a.doctor_id
      LEFT JOIN conversations c ON c.patient_id = pt.id
      WHERE a.starts_at >= v_day::timestamp AT TIME ZONE cfg('timezone') AND a.starts_at < (v_day + 1)::timestamp AT TIME ZONE cfg('timezone');
    RETURN desk_reply(200, v_out);

  ELSIF v_action IN ('noshow', 'undo_noshow') THEN
    BEGIN
      UPDATE appointments SET status = CASE v_action WHEN 'noshow' THEN 'no_show' ELSE 'booked' END
       WHERE id = v_id AND starts_at < now() AND CASE v_action WHEN 'noshow' THEN status IN ('booked','confirmed') ELSE status = 'no_show' END;
    EXCEPTION WHEN exclusion_violation OR check_violation THEN RETURN desk_error(409, 'ما بقدر أرجّع هذا الموعد لأنه بيتعارض مع موعد ثاني.'); END;
    IF NOT FOUND THEN RETURN desk_error(409, 'هذا الموعد لسه ما بدأ أو تغيّرت حالته.'); END IF;
    RETURN desk_reply(200, '{"ok":true}');

  ELSIF v_action = 'report' THEN
    RETURN desk_reply(200, jsonb_build_object('stats', week_stats(), 'errors', (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.id DESC), '[]') FROM
      (SELECT id, workflow, node, message, created_at FROM error_log ORDER BY id DESC LIMIT 10) e)));
  END IF;

  -- everything below works on one conversation
  SELECT * INTO v_conv FROM conversations WHERE id = v_id FOR UPDATE;
  IF v_conv.id IS NULL THEN RETURN desk_error(404, 'المحادثة غير موجودة.'); END IF;

  IF v_action = 'thread' THEN
    UPDATE conversations SET staff_read_at = clock_timestamp() WHERE id = v_id;
    SELECT jsonb_build_object('id', v_id, 'mode', v_conv.mode, 'name', coalesce(pt.name, '+' || pt.phone), 'phone', pt.phone,
      'can_reply', coalesce(v_conv.last_inbound_at > now() - interval '24 hours', false),
      'reason_label', (SELECT reason_label(reason) FROM handoffs WHERE conversation_id = v_id AND closed_at IS NULL),
      'messages', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', m.id, 'author', m.author, 'kind', m.kind, 'body', m.body, 'at', m.created_at) ORDER BY m.id), '[]')
                   FROM (SELECT * FROM messages WHERE conversation_id = v_id ORDER BY id DESC LIMIT 100) m),
      'appointments', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', a.id, 'service', s.name_ar, 'when', ar_when(a.starts_at), 'doctor', d.name_ar, 'status', a.status,
                   'past', a.starts_at < now()) ORDER BY a.starts_at DESC), '[]') FROM (SELECT * FROM appointments WHERE patient_id = pt.id ORDER BY starts_at DESC LIMIT 6) a
                   JOIN services s ON s.id = a.service_id JOIN doctors d ON d.id = a.doctor_id)) INTO v_out
      FROM patients pt WHERE pt.id = v_conv.patient_id;
    RETURN desk_reply(200, v_out);
  ELSIF v_action = 'takeover' THEN
    UPDATE conversations SET mode = 'human', human_since = now(), context = '{}' WHERE id = v_id;
    INSERT INTO handoffs (conversation_id, reason) VALUES (v_id, 'staff') ON CONFLICT DO NOTHING;
    RETURN desk_reply(200, '{"ok":true}');
  ELSIF v_action = 'release' THEN
    UPDATE conversations SET mode = 'bot', human_since = NULL, unclear_count = 0 WHERE id = v_id;
    UPDATE handoffs SET closed_at = now() WHERE conversation_id = v_id AND closed_at IS NULL;
    RETURN desk_reply(200, '{"ok":true}');
  ELSIF v_action = 'reply' THEN
    v_text := trim(coalesce(p->>'text', ''));
    IF v_text = '' OR length(v_text) > 4000 THEN RETURN desk_error(422, 'اكتب ردًا أقصر من 4000 حرف.'); END IF;
    IF v_conv.last_inbound_at IS NULL OR v_conv.last_inbound_at < now() - interval '24 hours' THEN
      RETURN desk_error(409, 'مرّ أكثر من 24 ساعة على آخر رسالة من المريض، وواتساب يمنع الرد الحر. اتصل فيه مباشرة.');
    END IF;
    -- stop the bot first, so it cannot answer at the same time
    UPDATE conversations SET mode = 'human', human_since = now(), context = '{}', staff_read_at = clock_timestamp() WHERE id = v_id;
    INSERT INTO handoffs (conversation_id, reason) VALUES (v_id, 'staff') ON CONFLICT DO NOTHING;
    RETURN desk_reply(200, '{"ok":true}', jsonb_build_object('conversation_id', v_id, 'phone_number_id', v_conv.phone_number_id, 'reply', v_text,
      'to_wa', (SELECT phone FROM patients WHERE id = v_conv.patient_id)));
  END IF;
  RETURN desk_error(400, 'طلب غير معروف.');
END $$;

-- Called only after WhatsApp accepted the staff reply.
CREATE FUNCTION desk_sent(p_conv int, p_text text) RETURNS jsonb LANGUAGE sql AS $$
  INSERT INTO messages (conversation_id, direction, author, body) VALUES (p_conv, 'out', 'staff', p_text);
  SELECT desk_reply(200, '{"ok":true}');
$$;

-- ---------------------------------------------------------------- 10. privacy: erase one patient on request
CREATE FUNCTION forget_patient(p_phone text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE v_phone text := normalize_phone(p_phone); v_id int; v_conv int;
BEGIN
  SELECT id INTO v_id FROM patients WHERE phone = v_phone;
  SELECT id INTO v_conv FROM conversations WHERE patient_id = v_id;
  DELETE FROM error_log WHERE message LIKE '%' || v_phone || '%';
  DELETE FROM reminders WHERE appointment_id IN (SELECT id FROM appointments WHERE patient_id = v_id);
  DELETE FROM appointments WHERE patient_id = v_id;
  DELETE FROM handoffs WHERE conversation_id = v_conv;
  DELETE FROM staff_events WHERE conversation_id = v_conv;
  DELETE FROM messages WHERE conversation_id = v_conv;
  DELETE FROM conversations WHERE id = v_conv;
  DELETE FROM leads WHERE phone = v_phone;
  DELETE FROM patients WHERE id = v_id;
  RETURN CASE WHEN v_id IS NULL THEN 'no patient with this phone' ELSE 'erased' END;
END $$;
