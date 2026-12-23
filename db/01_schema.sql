-- Clinic Lead-to-Booking: tables and constraints (PostgreSQL 16)
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pgcrypto;   -- staff password hashing

CREATE TABLE settings (
  key   text PRIMARY KEY,
  value text NOT NULL,
  note  text
);

CREATE TABLE services (
  id serial PRIMARY KEY,
  code text UNIQUE NOT NULL,
  name_ar text NOT NULL,
  minutes int NOT NULL CHECK (minutes BETWEEN 5 AND 240),
  price_jod numeric(8,2) NOT NULL CHECK (price_jod >= 0),
  active boolean NOT NULL DEFAULT true
);

CREATE TABLE doctors (
  id serial PRIMARY KEY,
  code text UNIQUE NOT NULL,
  name_ar text NOT NULL,
  active boolean NOT NULL DEFAULT true
);

CREATE TABLE doctor_services (
  doctor_id  int REFERENCES doctors  ON DELETE CASCADE,
  service_id int REFERENCES services ON DELETE CASCADE,
  PRIMARY KEY (doctor_id, service_id)
);

-- One row per shift. A lunch break is simply the gap between two rows.
CREATE TABLE working_hours (
  id serial PRIMARY KEY,
  doctor_id int NOT NULL REFERENCES doctors ON DELETE CASCADE,
  weekday int NOT NULL CHECK (weekday BETWEEN 0 AND 6),  -- 0 = Sunday
  opens  time NOT NULL,
  closes time NOT NULL,
  CHECK (closes > opens)
);

-- doctor_id NULL = the whole clinic is closed that day
CREATE TABLE closures (
  id serial PRIMARY KEY,
  day date NOT NULL,
  doctor_id int REFERENCES doctors ON DELETE CASCADE,
  reason text
);

CREATE TABLE faqs (
  key text PRIMARY KEY,
  topic text NOT NULL,       -- shown to the AI so it can pick a key
  answer_ar text NOT NULL    -- sent to the patient word for word
);

CREATE TABLE patients (
  id serial PRIMARY KEY,
  phone text UNIQUE NOT NULL CHECK (phone ~ '^[0-9]{8,15}$'),
  name text,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE leads (
  id serial PRIMARY KEY,
  source text NOT NULL CHECK (source IN ('whatsapp','website')),
  phone text NOT NULL,
  name text,
  service_id int REFERENCES services,
  note text,
  status text NOT NULL DEFAULT 'new' CHECK (status IN ('new','contacted','booked')),
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX leads_phone_idx ON leads (phone, created_at DESC);

CREATE TABLE conversations (
  id serial PRIMARY KEY,
  patient_id int UNIQUE NOT NULL REFERENCES patients,
  phone_number_id text NOT NULL,
  mode text NOT NULL DEFAULT 'bot' CHECK (mode IN ('bot','human')),
  human_since timestamptz,
  context jsonb NOT NULL DEFAULT '{}',   -- where the patient is in the booking dialogue
  unclear_count int NOT NULL DEFAULT 0,
  last_inbound_at timestamptz,
  staff_read_at timestamptz              -- last time staff opened the chat
);

CREATE TABLE messages (
  id bigserial PRIMARY KEY,
  conversation_id int NOT NULL REFERENCES conversations,
  wa_message_id text UNIQUE,             -- blocks duplicate deliveries from Meta
  direction text NOT NULL CHECK (direction IN ('in','out')),
  author text NOT NULL CHECK (author IN ('patient','bot','staff')),
  kind text NOT NULL DEFAULT 'text',
  body text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX messages_conv_idx ON messages (conversation_id, id DESC);

CREATE TABLE appointments (
  id serial PRIMARY KEY,
  patient_id int NOT NULL REFERENCES patients,
  doctor_id  int NOT NULL REFERENCES doctors,
  service_id int NOT NULL REFERENCES services,
  starts_at timestamptz NOT NULL,
  ends_at   timestamptz NOT NULL,
  status text NOT NULL DEFAULT 'booked'
    CHECK (status IN ('booked','confirmed','cancelled','no_show')),
  scheduled_at timestamptz NOT NULL DEFAULT now(),  -- last time it was booked or moved
  created_at   timestamptz NOT NULL DEFAULT now(),
  CHECK (ends_at > starts_at),
  -- The database itself refuses overlapping appointments.
  CONSTRAINT doctor_no_overlap EXCLUDE USING gist
    (doctor_id WITH =, tstzrange(starts_at, ends_at) WITH &&) WHERE (status IN ('booked','confirmed')),
  CONSTRAINT patient_no_overlap EXCLUDE USING gist
    (patient_id WITH =, tstzrange(starts_at, ends_at) WITH &&) WHERE (status IN ('booked','confirmed'))
);

CREATE TABLE reminders (
  id serial PRIMARY KEY,
  appointment_id int NOT NULL REFERENCES appointments,
  for_time timestamptz NOT NULL,         -- moving the appointment allows a new reminder
  status text NOT NULL DEFAULT 'sending' CHECK (status IN ('sending','sent','failed')),
  attempts int NOT NULL DEFAULT 1,
  last_error text,
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (appointment_id, for_time)
);

CREATE TABLE handoffs (
  id serial PRIMARY KEY,
  conversation_id int NOT NULL REFERENCES conversations,
  reason text NOT NULL,
  opened_at timestamptz NOT NULL DEFAULT now(),
  closed_at timestamptz
);
CREATE UNIQUE INDEX one_open_handoff ON handoffs (conversation_id) WHERE closed_at IS NULL;

CREATE TABLE error_log (
  id bigserial PRIMARY KEY,
  workflow text, node text, message text, execution_id text,
  created_at timestamptz NOT NULL DEFAULT now()
);

-- Staff desk
CREATE TABLE staff_events (              -- what staff should know: bookings, changes, handoffs, errors
  id bigserial PRIMARY KEY,
  kind text NOT NULL,
  conversation_id int REFERENCES conversations,
  body text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE staff_sessions (
  token_hash text PRIMARY KEY,           -- the token itself is never stored
  expires_at timestamptz NOT NULL
);
CREATE TABLE staff_login_failures (at timestamptz NOT NULL DEFAULT now());
