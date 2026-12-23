# Runbook

| What happens | What the system does | What a person does |
|---|---|---|
| Gemini is down or returns nonsense | The patient goes to staff. Numbers and the words حجز، تأكيد، تغيير، إلغاء، موظف keep working | Check the key and quota |
| WhatsApp rejects a bot reply | 3 attempts, then it is logged and shown on the staff desk | Read the error, contact the patient |
| WhatsApp rejects a staff reply | The desk says so, keeps the text, and does not show it as sent | Try again or call |
| PostgreSQL is down | Meta gets an error instead of a confirmation, so it should deliver the messages again | `docker start clinic-db-postgres-1` |
| n8n is starting up | Its startup page answers Meta, so a message in those seconds can be lost | Restart n8n outside clinic hours |
| The computer is off | Nothing runs. Reminders resume if the appointment is over 2 hours away | Use a server for a real clinic |
| Staff forget to return the bot | The bot resumes 12 hours after the last staff action (`human_timeout_hours`) | |
| A reminder stays `sending` | The run stopped between sending and saving. It is not resent, to avoid a double message | Check with the patient |

Stop the bot immediately: unpublish workflow 01 in n8n.

## Known limits

- One clinic branch, Arabic replies, text only. Photos and voice notes go to staff, who see that a file arrived but not the file.
- One shared staff password, and the desk opens only on the clinic computer.
- WhatsApp users who hide their phone number cannot be answered; the event is logged.
- Staff can write freely only within 24 hours of the patient's last message (WhatsApp rule).
- Demo setup. A real clinic needs a server, its own number, a strong database password, a privacy review and a check of local health-data rules.
