-- Demo data only. The clinic, the doctors and the address are fictional.
INSERT INTO settings (key, value, note) VALUES
 ('clinic_name', 'عيادة ياسمين لطب الأسنان', 'Fictional demo clinic'),
 ('clinic_address', 'شارع الياسمين 10، عمّان', 'Fictional address'),
 ('timezone', 'Asia/Amman', NULL),
 ('emergency_number', '911', 'Jordan'),
 ('phone_number_id', 'YOUR_PHONE_NUMBER_ID', 'Meta: Phone Number ID'),
 ('clinic_whatsapp', '15550000000', 'Number patients write to, digits only'),
 ('meta_verify_token', replace(gen_random_uuid()::text, '-', ''), 'Paste as Verify token in Meta'),
 ('reminder_template', 'appointment_reminder|ar', 'template name|language'),
 ('reminder_hours', '24', NULL),
 ('min_notice_hours', '2', 'Earliest booking from now'),
 ('booking_horizon_days', '30', NULL),
 ('human_timeout_hours', '12', 'Bot resumes if staff never close the handoff'),
 ('max_messages_10min', '25', 'Per patient'),
 ('max_web_leads_hour', '60', 'Whole form');

INSERT INTO services (code, name_ar, minutes, price_jod) VALUES
 ('checkup', 'كشف واستشارة', 30, 10), ('cleaning', 'تنظيف أسنان', 30, 25),
 ('filling', 'حشوة', 45, 35), ('whitening', 'تبييض أسنان', 60, 120);
INSERT INTO doctors (code, name_ar) VALUES ('sara', 'د. سارة'), ('omar', 'د. عمر');
INSERT INTO doctor_services SELECT d.id, s.id FROM doctors d, services s WHERE NOT (d.code = 'sara' AND s.code = 'whitening');

-- Saturday to Thursday. Friday closed. 0 = Sunday, 6 = Saturday
INSERT INTO working_hours (doctor_id, weekday, opens, closes)
SELECT d.id, w, h.o::time, h.c::time FROM unnest(ARRAY[0,1,2,3,4,6]) w,
 (VALUES ('sara','09:00','13:00'), ('sara','14:00','17:00'), ('omar','12:00','16:00'), ('omar','17:00','20:00')) h(code, o, c)
JOIN doctors d ON d.code = h.code;

INSERT INTO faqs (key, topic, answer_ar) VALUES
 ('prices', 'price or cost of services', 'تُقرأ من جدول الخدمات'),
 ('hours', 'opening hours, days off', 'دوامنا من السبت إلى الخميس، من 9 صباحًا حتى 8 مساءً. الجمعة عطلة.'),
 ('location', 'address, how to get there', 'عنواننا: شارع الياسمين 10، عمّان.'),
 ('insurance', 'insurance coverage', 'بنستقبل بعض شركات التأمين. جيب بطاقة التأمين معك وبنتأكد من التغطية قبل بدء العلاج.'),
 ('payment', 'payment methods, installments', 'الدفع نقدًا أو بالبطاقة في العيادة.'),
 ('parking', 'parking', 'في موقف سيارات مجاني أمام العيادة.');
