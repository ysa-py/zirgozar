# اتصال خودکار حساب GitHub و ساخت مخزن در Zirgozar

این قابلیت در صفحهٔ **سرویس‌ها → Zirgozar → GitHub Tunnel** است. برای هر حساب
جدید لازم نیست ترمینال باز کنید، توکن دستی بسازید یا اسکریپت
`propagate-github-tunnel.sh` را اجرا کنید.

## مراحل

1. به‌صورت پیش‌فرض، یک **GitHub App** با Device Flow فعال ثبت کنید و
   **GitHub App client ID** عمومی آن را ذخیره کنید
   (`zirgozar_gt_rotate.rotation.github_app_client_id` و
   `oauth_provider=github_app_device_flow`). در این حالت فقط scope برابر
   `offline_access` درخواست می‌شود و مجوزها در ثبت GitHub App تنظیم می‌شوند؛
   هیچ private key یا client secret روی روتر ذخیره نمی‌شود. حساب‌های قدیمی OAuth
   App با انتخاب صریح `legacy_oauth_app` و `oauth_client_id` سازگار می‌مانند.
   ثبت واقعی GitHub App و تأیید مالک حساب هنوز لازم است.
2. نام مخزن مقصد (پیش‌فرض `gh-tunnel`، همیشه خصوصی)، نام شاخه (خالی یعنی شاخهٔ
   پیش‌فرض مخزن) و این‌که `GT_ROTATE_ENABLED=true` تنظیم شود و یک اجرای آزمایشی
   امن `dry_run=true` انجام شود یا نه را مشخص کنید.
3. یک برچسب حساب وارد کنید و **Connect GitHub account** را بزنید. صفحه کد کوتاه
   `user_code` و نشانی `https://github.com/login/device` را نشان می‌دهد. مالک حساب
   دسترسی `repo workflow offline_access` را در GitHub تأیید می‌کند. `offline_access`
   توکن دسترسی منقضی‌شونده و refresh token چرخشی می‌دهد. روتر رمز یا کد دومرحله‌ای
   شما را نمی‌بیند و client secret روی روتر ذخیره نمی‌شود.
4. یک کارگر پس‌زمینه‌ای `zgz-gt-provision` را اجرا می‌کند: توکن را با
   `GET /user` بررسی می‌کند، مخزن خصوصی می‌سازد (یا مخزن موجود را با احتیاط
   دوباره استفاده می‌کند)، فقط دو فایل
   `.github/workflows/gt-rotate-dispatch.yml` و
   `contrib/github-tunnel-proxy/rotate/gh-account-rotator.mjs` را با Contents API
   می‌نویسد، توکن حساب را به‌صورت رمزشده در Secret مخزن `GT_TOKENS_JSON`
   می‌گذارد، در صورت انتخاب `GT_ROTATE_ENABLED=true` را تنظیم می‌کند، ثبت
   Workflow را در GitHub بررسی می‌کند و یک اجرای آزمایشی امن را اجرا و نتیجهٔ آن
   را در صفحه نشان می‌دهد.

برای اجرای زمان‌بندی‌شده، کارگر پس‌زمینه پس از راه‌اندازی مجدد یا پیش از انقضای توکن، دستور `refresh` را اجرا می‌کند: توکن دسترسی و refresh token را با درخواست رسمی device-flow refresh (بدون client secret) جایگزین می‌کند، تاریخ انقضای هر دو را ذخیره می‌کند و Secret مخزن `GT_TOKENS_JSON` را با توکن تازه به‌روز می‌کند. refresh token هرگز در Secret مخزن قرار نمی‌گیرد. اگر توکن یا refresh token باطل، منقضی یا لغوشده باشد وضعیت `reauth_required` نشان داده می‌شود و مالک حساب باید دوباره اجازه دهد. مسیرهای شبکهٔ GitHub را می‌توان با `github_paths_json` به‌صورت صریح تنظیم کرد (مستقیم، proxy مورد اعتماد، رابط VPN یا IPv4/IPv6)؛ هیچ proxy عمومی خودکار اضافه نمی‌شود و بررسی TLS هرگز خاموش نمی‌شود.

پروژهٔ کامل Zirgozar هرگز داخل مخزن حساب کلون یا Fork نمی‌شود. فایل‌ها و
کامیت‌های نامرتبط در مخزن موجود دست‌نخورده می‌مانند. اگر برچسب دوم همان
شناسهٔ عددی حساب GitHub را داشته باشد، پیش از ساخت مخزن با خطای
`duplicate_account` رد می‌شود. درخواست‌های هم‌زمان با قفل فایلی هر حساب
سریال می‌شوند تا دو مخزن ساخته نشود. این بررسی وضعیت‌های تأییدنشده، در حال
اجرا و ناموفق را هم شامل می‌شود، چون ممکن است مخزن در اجرای قطع‌شده ساخته شده
باشد. برچسب قبلی را حذف کنید یا دوباره از همان استفاده کنید.

## فعال‌سازی یک‌باره

گزینهٔ **Automatic provisioning when a token is stored** (`auto_provision=1`،
پیش‌فرض خاموش) را یک بار فعال کنید. بعد از آن، ذخیرهٔ هر توکن جدید در LuCI کارگر
پس‌زمینه را خودکار در صف می‌گذارد و درخواست rpcd فوراً برمی‌گردد. قفل
`mkdir` برای هر برچسب در پوشهٔ زمان اجرا از اجرای هم‌زمان جلوگیری می‌کند. وضعیت
کار و OAuth در `/etc/zirgozar/gt-provision` (گزینهٔ `provision_state_dir`) ذخیره
می‌شود و سرویس init کارهای در صف یا نیمه‌تمام را پس از راه‌اندازی مجدد روتر
ادامه می‌دهد. دکمهٔ **Provision** کار ناموفق را دوباره
اجرا می‌کند.

## دسترسی‌های لازم برای PAT

برای GitHub App یا Fine-grained PAT: دسترسی **Repository creation: write**
روش ترجیحی است و **Administration: write** جایگزین پذیرفته‌شده برای ساخت مخزن
است؛ هر دو با هم لازم نیستند. همچنین **Contents: read/write**، **Workflows:
read/write**، **Secrets: read/write**، **Variables: read/write** فقط وقتی چرخش
زمان‌بندی‌شده فعال است، **Actions: read/write** برای اجرای آزمایشی، و **Metadata:
read** برای خواندن مخزن. برای Classic PAT: `repo` و `workflow`.

نمایش مخزن با گزینهٔ `provision_visibility` کنترل می‌شود (پیش‌فرض `private`،
مقدار `public` فقط با انتخاب صریح مدیر). نمایش مخزن موجود هرگز خودکار تغییر
نمی‌کند و اگر با سیاست نخواند، کار با خطای `visibility_mismatch` متوقف می‌شود.
برای مخزن تازه با شاخهٔ سفارشی، شاخه از کامیت تأییدشدهٔ شاخهٔ پیش‌فرض ساخته و
تأیید می‌شود. هر مخزن فقط توکن همان حساب را در secret خود دارد و توکن‌های حسابی
دیگر یا refresh token در آن قرار نمی‌گیرند؛ انتخاب میان چند حساب در مدیر lease
محلی و round-robin آفلاین روتر انجام می‌شود. خطای ذخیرهٔ وضعیت با
`STATE_PERSISTENCE_FAILED` متوقف می‌شود و هرگز موفقیت جعلی گزارش نمی‌شود.

## خطاها و امنیت

خطاها دقیق دسته‌بندی می‌شوند: `invalid_token`، `github_rate_limited`،
`missing_permission_secrets`، `missing_permission_workflows`،
`branch_not_found`، `network_dns`، `network_tcp`، `network_tls` و غیره. توکن هرگز
چاپ، ثبت در لاگ، برگردانده‌شدن به مرورگر یا قرارگرفتن در argv نمی‌شود. فایل توکن
`0600` و پوشهٔ آن `0700` است. اگر GitHub در دسترس نباشد، کار با خطای شبکه ثبت
می‌شود و بعداً می‌توان دوباره تلاش کرد. هیچ توکنی فیلترینگ، DPI یا محدودیت نرخ
GitHub را دور نمی‌زند و GitHub Actions فقط کنترل‌پلین است، نه سرور تونل.
