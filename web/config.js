// Where the form sends leads. On this computer it goes through the clinic pages server.
// For a public demo page, replace the last address with https://YOUR-DOMAIN/webhook/clinic-lead
window.CLINIC_API = location.port === '8090' ? '/api/lead' : 'http://localhost:5678/webhook/clinic-lead';
