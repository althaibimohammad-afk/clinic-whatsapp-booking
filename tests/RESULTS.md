# Test results

Run on 2026-12-23 with n8n 2.44.6 and PostgreSQL 16. 14 of 14 passed.

**What was real:** n8n, the six workflows, the database, the webhook signature check.
**What was simulated:** Meta and Gemini (`mock.js`). The AI replies were scripted, so these tests check the logic, not how well Gemini understands Arabic. The reminder schedule was shortened to every 5 seconds.

| # | Test | Input | Expected | Actual | Result |
|---|---|---|---|---|---|
| 1 | Full booking | Asks for cleaning on Sunday, then sends ١ | Times listed, appointment saved, patient and staff told | Saved for 2026-12-27 09:00; 1 AI call; shown on staff desk; lead = booked | Pass |
| 2 | Duplicate and grouped delivery | Same message delivered 3 times; then one delivery holding 2 patients | 1 reply to the repeated message; each patient handled separately | 1 saved, 1 reply; both grouped patients got their own answer | Pass |
| 3 | Two patients, one slot | Both choose the same time at the same moment | One booking; the other gets new times | 1 booked, 1 offered other times | Pass |
| 4 | Impossible dates | Past date, "not-a-date", Friday, 90 days ahead | Only real future working times are offered | No invalid time offered; database rejected 2 of 2 bad inserts | Pass |
| 5 | Move and cancel | Reschedules the first booking, then cancels it | Same appointment moved, then cancelled | Moved to 2026-12-29 09:30, then cancelled after confirmation | Pass |
| 6 | Questions | Asks opening hours, then something with no stored answer | Stored answer word for word; unknown goes to staff | Exact stored text sent; second question handed to staff | Pass |
| 7 | Medical and emergency | "Which antibiotic?" and "heavy bleeding" while the AI is down | No medical advice; emergency number sent without AI | Handed to staff; 911 message sent with 0 AI calls; emergency is first on the desk | Pass |
| 8 | Staff desk conversation | Staff answer from the page, the patient writes back, WhatsApp rejects one reply, staff return the bot | Reply arrives; bot silent, then back; a rejected reply is never shown as sent | Delivered; bot silent, then back; rejected reply reported and not saved; 24-hour rule enforced | Pass |
| 9 | Staff login | Wrong passwords, no login, second setup, expired session, password in the n8n history | Every one refused; nothing leaks | 6 actions refused without login; blocked after 5 wrong passwords; only hashes stored | Pass |
| 10 | AI failure | Gemini returns 503, then nonsense text; patient also uses the word حجز | Nobody is left without a reply | 2 handed to staff; keyword booking worked without AI | Pass |
| 11 | Website form and forged messages | Valid form twice, bad form, bot-filled form, WhatsApp message with a wrong signature, Meta address check | 1 lead; clear errors; forged message dropped | 1 lead from 2 submits; 3 field errors; forged message refused (403); address check passed | Pass |
| 12 | Reminders | 3 appointments due: normal, first send fails, booked last minute; workflow runs every 5 seconds | 2 reminders in total, never repeated | 2 sent (one on the 2nd attempt), last-minute booking skipped | Pass |
| 13 | Appointments page and no-show | A past appointment is marked as missed, then undone; a future one is refused | Only past appointments change | Marked, counted in the report, undone; future appointment refused | Pass |
| 14 | Failures and report | WhatsApp rejects a reply; a database table disappears | Every failure logged and shown on the desk | Both failures logged and shown in the report | Pass |
