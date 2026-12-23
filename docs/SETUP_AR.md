# دليل التشغيل

المشروع يُركّب داخل n8n الموجود عندك على المنفذ 5678. لا يعيد تشغيله ولا يغيّر إعداداته.

إذا ما عندك n8n، شغّل `docker compose up -d` بدل الخطوة 1. بيفتح على المنفذ 5679، والملفات داخل الحاوية في `/import`

كل الأوامر من داخل مجلد المشروع في PowerShell.

## قبل البداية: أرقامك

من صفحة API Setup في Meta خذ رقمين، وضعهما قبل أول تشغيل:

رقم الهاتف التجريبي ومعرّفه، في `db/03_seed.sql`، بدل:

```
YOUR_PHONE_NUMBER_ID
15550000000
```

معرّف حساب واتساب، في ملف المفاتيح الذي ستستورده، بدل:

```
YOUR_WHATSAPP_ACCOUNT_ID
```

## 1. قاعدة البيانات والاستيراد

```powershell
docker compose -f docker-compose.existing-n8n.yml up -d
docker cp workflows n8n:/tmp/clinic-workflows
docker cp credentials.existing-n8n.json n8n:/tmp/clinic-credentials.json
docker exec n8n n8n import:credentials --input=/tmp/clinic-credentials.json
docker exec n8n n8n import:workflow --separate --input=/tmp/clinic-workflows
```

مرة واحدة فقط. إعادة الاستيراد تمسح المفاتيح.

## 2. الرابط العام

من حساب ngrok المجاني خذ النطاق الثابت والـ authtoken:

```powershell
Copy-Item .env.example .env
notepad .env
docker compose -f docker-compose.public.yml up -d
```

اكتب النطاق بدون `https://`

افتح نطاقك في المتصفح. لازم يظهر 404، وهذا يعني أن محرر n8n غير مكشوف.

لإيقاف الرابط العام في أي وقت:

```powershell
docker compose -f docker-compose.public.yml down
```

## 3. المفاتيح داخل n8n

**Clinic Meta App Secret**

من App settings > Basic انسخ App Secret إلى خانة HMAC Secret

**Clinic WhatsApp Send**

الـ Access Token الدائم. طريقته في الخطوة 4.

**Clinic Gemini**

مفتاح من Google AI Studio

مفتاح PostgreSQL جاهز.

## 4. المفتاح الدائم من Meta

افتح Business Settings ثم System users

```
Add > create a system user (Admin)
Assign assets > App: Clinic Booking Demo > Manage app
Assign assets > WhatsApp account > Manage WhatsApp Business accounts
Generate token > whatsapp_business_messaging, whatsapp_business_management
```

الصقه مباشرة في n8n ولا ترسله لأحد.

## 5. التفعيل بالترتيب

افتح كل workflow واضغط Publish بهذا الترتيب:

```
06 Error Handler
02 Booking Assistant
03 Website Leads
04 Staff Desk
01 Inbox
```

اترك `05 Reminders` لحد ما توافق Meta على قالب التذكير (الخطوة 9).

## 6. مكتب الموظف

افتح:

```
http://localhost:8090/desk.html
```

أول مرة تختار كلمة سر للموظفين. الصفحة تفتح من هذا الجهاز فقط، وليست على الإنترنت.

من الصفحة: الرد على المرضى، إرجاع البوت، مواعيد اليوم، تسجيل عدم الحضور، وأرقام آخر 7 أيام.

نسيت كلمة السر؟ هذا الأمر يمسحها، وتختار واحدة جديدة من الصفحة:

```powershell
docker exec clinic-db-postgres-1 psql -U clinic -d clinic -c "DELETE FROM settings WHERE key='staff_password'" -c "DELETE FROM staff_sessions"
```

موقع العيادة نفسه: `http://localhost:8090`

## 7. ربط واتساب

اعرض كلمة التحقق:

```powershell
docker exec clinic-db-postgres-1 psql -U clinic -d clinic -qAt -c "SELECT value FROM settings WHERE key='meta_verify_token'"
```

في تطبيق Meta افتح إعداد الـ Webhook لواتساب:

```
Callback URL:  https://YOUR-DOMAIN.ngrok-free.app/webhook/clinic-whatsapp
Verify token:  الكلمة من الأمر السابق
```

بعد الحفظ فعّل الاشتراك في `messages`

ثم اربط حساب واتساب بالتطبيق. بدون هذه الخطوة تنحفظ الإعدادات ولا تصل أي رسالة:

```powershell
$s = Read-Host "WhatsApp token" -AsSecureString
$t = (New-Object System.Net.NetworkCredential('', $s)).Password.Trim()
Invoke-RestMethod -Method Post "https://graph.facebook.com/v25.0/YOUR_WHATSAPP_ACCOUNT_ID/subscribed_apps" -Headers @{ Authorization = "Bearer $t" }
Remove-Variable t, s
```

لازم يطلع `success True`

## 8. إذا لم تصل الرسائل

شوف مين وصل للبوابة:

```powershell
docker compose -f docker-compose.public.yml logs --tail 10 gate
```

لا يوجد POST من Meta: أعد خطوة ربط الحساب أعلاه.

يوجد POST ومعه 403: قيمة App Secret في n8n غير مطابقة.

يوجد POST ومعه 200: افتح "آخر 7 أيام" في مكتب الموظف وشوف الأخطاء.

## 9. قالب التذكير

من WhatsApp Manager ثم Message templates أنشئ قالبًا:

```
Name:      appointment_reminder
Category:  Utility
Language:  Arabic
```

النص:

```
مرحبًا {{1}}، نذكّرك بموعد {{2}} يوم {{3}} مع {{4}}. للتأكيد اكتب: تأكيد. للتغيير اكتب: تغيير. للإلغاء اكتب: إلغاء.
```

أمثلة المتغيرات: ليلى، تنظيف أسنان، الأحد 27/12 الساعة 9:00 صباحًا، د. سارة

الحجز يعمل قبل الموافقة على القالب. التذكير فقط ينتظرها.

## 10. تجربة حية من هاتفك

أرسل هذه الرسائل للرقم التجريبي وقارن:

- مرحبا: ترحيب
- بدي أنظف أسناني يوم الأحد: قائمة أوقات
- رقم من القائمة: تأكيد الحجز
- قديش سعر التبييض: قائمة الأسعار
- وين موقعكم: العنوان
- غيّرلي الموعد ليوم الثلاثاء العصر: أوقات بعد الظهر
- بدي ألغي: يسأل قبل الإلغاء
- سني بوجعني، شو آخذ دواء: تحويل لموظف، وتظهر المحادثة في مكتب الموظف

## إدارة يومية

تعديل الأسعار أو الدوام أو الإجابات يتم من قاعدة البيانات، بدون تعديل الـ workflows. أمثلة:

```sql
UPDATE services SET price_jod = 30 WHERE code = 'cleaning';
INSERT INTO closures (day, reason) VALUES ('2027-01-01', 'عطلة');
UPDATE faqs SET answer_ar = 'النص الجديد' WHERE key = 'parking';
SELECT forget_patient('0791234567');  -- حذف كل بيانات مريض
```

غيّر الأسعار في صفحة الهبوط أيضًا، لأنها مكتوبة فيها يدويًا.

نسخة احتياطية:

```powershell
docker exec clinic-db-postgres-1 pg_dump -U clinic -d clinic -f /tmp/backup.sql
docker cp clinic-db-postgres-1:/tmp/backup.sql ./backup.sql
```

إيقاف قاعدة البيانات بدون حذفها: `docker stop clinic-db-postgres-1`
