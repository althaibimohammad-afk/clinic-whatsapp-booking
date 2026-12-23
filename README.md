# Clinic Lead-to-Booking on WhatsApp

Clinics lose patients when WhatsApp messages wait for an answer. This system replies right away, offers real free times, books, reminds the patient, and hands the chat to a person when it should.

![WhatsApp booking for clinics: a booking chat beside the staff desk](docs/screenshots/cover-en.png)

**[Watch the 65-second demo](docs/video/demo-en.mp4)** ([Arabic captions](docs/video/demo-ar.mp4))

> Portfolio project. The clinic, doctors, prices and address are fictional.

## What it does

- **Books, moves and cancels** appointments from normal Arabic text
- **Never double-books.** The database rejects overlaps, even when two patients choose the same slot at the same moment
- **Never invents.** The AI returns codes only. Times, prices and answers come from PostgreSQL
- **Has a staff desk.** Waiting chats, replies that reach the patient's WhatsApp, today's appointments, no-shows and the last 7 days
- **Gives no medical advice.** Medical questions go to staff; clear emergency phrases get the emergency number without waiting for the AI
- **Turns website visitors into chats** with a form that opens WhatsApp with the message already written
- **Stays private.** A small gate exposes two addresses only. The n8n editor and the staff desk are never public
- **Reminds** patients 24 hours before, once the WhatsApp template is approved

## How it works

```mermaid
flowchart LR
  W[WhatsApp] --> I[01 Inbox<br>signature, duplicates]
  F[Website form] --> L[03 Website Leads]
  L -->|WhatsApp link| W
  I --> A[02 Booking Assistant]
  A <--> G[Gemini<br>understands only]
  A <--> P[(PostgreSQL<br>rules, bookings)]
  A -->|reply| W
  D[Staff desk page] <--> S[04 Staff Desk] <--> P
  S -->|staff reply| W
  P --> R[05 Reminders] --> W
  E[06 Error Handler] --> P
```

## The six workflows

### 01 Inbox

Receives every WhatsApp message. It refuses anything without Meta's signature, saves the message before confirming it, and drops duplicates.

![01 Inbox](docs/screenshots/01-inbox.png)

### 02 Booking Assistant

The core. It routes the message, lets Gemini read free text, then books, answers or hands over. A number picked from the bot's own list skips the AI.

![02 Booking Assistant](docs/screenshots/02-booking-assistant.png)

### 03 Website Leads

Checks and saves the website form, then returns a WhatsApp link with the message already written.

![03 Website Leads](docs/screenshots/03-website-leads.png)

### 04 Staff Desk

Runs the staff page: login, chats, appointments and numbers. A staff reply is saved only after WhatsApp accepts it.

![04 Staff Desk](docs/screenshots/04-staff-desk.png)

### 05 Reminders

Checks every 15 minutes and sends each reminder once, 24 hours before the appointment. A failed send is tried up to 3 times.

![05 Reminders](docs/screenshots/05-reminders.png)

### 06 Error Handler

When any workflow fails, it saves the error and shows it on the staff desk.

![06 Error Handler](docs/screenshots/06-error-handler.png)

## Screens

Staff desk, with a medical question handed to a person:

![Staff desk](docs/screenshots/desk-chat.png)

| Appointments | Last 7 days |
|---|---|
| ![Appointments of the day](docs/screenshots/desk-day.png) | ![Leads, bookings and no-shows](docs/screenshots/desk-report.png) |

| New bookings and waiting chats | Clinic website |
|---|---|
| ![Latest events](docs/screenshots/desk-events.png) | ![Website with booking form](docs/screenshots/landing-desktop.png) |

## Tests

14 of 14 end-to-end tests passed on n8n 2.44.6 and PostgreSQL 16. See [the results](tests/RESULTS.md). Meta and Gemini were simulated there, so those tests prove the logic. The live system has also booked and cancelled an appointment through real WhatsApp and Gemini.

## Run it

Works inside an n8n you already run, without changing its settings, or from scratch with `docker compose up -d`. Needs Docker Desktop, a Meta app with a WhatsApp test number, a Gemini key and a free ngrok domain. Step by step in Arabic: [docs/SETUP_AR.md](docs/SETUP_AR.md)

## Files

| Path | Content |
|---|---|
| `workflows/` | Six n8n workflows, and `build.py`, which generates them |
| `db/` | Tables, booking rules, demo data |
| `web/` | Clinic website with the form, staff desk, privacy page |
| `docs/` | Setup, [runbook and known limits](docs/RUNBOOK.md), screenshots, demo video |
| `tests/` | Test runner, simulated services, results |
