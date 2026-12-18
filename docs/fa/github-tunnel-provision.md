# راهنمای فارسی راه‌اندازی و مهاجرت GitHub در Zirgozar

**وضعیت این مستند: کنترل‌پلین GitHub؛ نه تونل VPN کامل**

این راهنما رفتار فعلی شاخهٔ fix/zirgozar-pr22-production-completion را توضیح می‌دهد. اتصال GitHub برای احراز هویت حساب، ساخت مخزن خصوصی، انتشار فایل‌های مدیریت‌شده و بررسی اجرای workflow است. در این نسخه، کلاینت کامل سمت روتر برای دریافت نشست، ساخت مسیر داده و عبور واقعی ترافیک اینترنت پیاده‌سازی نشده است؛ بنابراین مشاهدهٔ وضعیت موفق GitHub به معنی فعال بودن VPN نیست.

## ۱. مرز امنیتی و سیاستی

- از GitHub Actions فقط برای CI، تست، build، انتشار و کارهای مرتبط با خود پروژه استفاده می‌شود.
- اجرای پراکسی یا تونل دائمی ترافیک کاربران روی GitHub-hosted Actions پشتیبانی نمی‌شود و نباید با کپی کردن workflow در مخزن‌های هر حساب دوباره فعال شود.
- برای هر Data Plane واقعی باید میزبان یا endpoint مستقل و مجاز داشته باشید که صریحاً استفادهٔ موردنظر را اجازه دهد. رایگان بودن احتمالی یک سرویس، مجوز استفادهٔ دائمی یا تضمین عدم هزینه نیست.
- هیچ پلن پولی یا سرویس پولی به‌صورت خودکار فعال نمی‌شود.

## ۲. ساخت و پیکربندی GitHub App

مالک حساب باید در GitHub یک GitHub App ثبت کند و Device Flow را فعال کند. کلاینت ID عمومی App را در تنظیمات روتر قرار دهید؛ کلید خصوصی App و client secret نباید در LuCI، UCI یا فایل‌های قابل‌مشاهدهٔ کاربر ذخیره شوند.

حداقل مجوزها را بر اساس عملیاتی که واقعاً فعال می‌کنید تنظیم کنید:
- Metadata: read برای بررسی هویت/مخزن.
- Repository creation: write برای POST ساخت مخزن؛ در صورت استفاده از مسیر جایگزین GitHub، Administration: write می‌تواند جایگزین باشد، نه اینکه لزوماً هر دو لازم باشند.
- Contents: write برای فایل‌های مدیریت‌شده.
- Workflows: write برای فایل workflow زیر .github/workflows/.
- Actions: read برای بررسی workflow و اجراها.
- Secrets: write فقط در مسیر قدیمی PAT که واقعاً به Secret نیاز دارد؛ GitHub App user-token path فعلی برای اعتبارنامهٔ خودش به Secret pool نیاز ندارد.
- Variables: write فقط وقتی تنظیم متغیرهای اختیاری rotation فعال شود.

مجوز واقعی را از پاسخ API و صفحهٔ تنظیمات GitHub App تأیید کنید. تست mock فقط رفتار کد را بررسی می‌کند و جایگزین consent واقعی نیست.

## ۳. تنظیمات UCI

گزینه‌های جاری در فایل zirgozar_gt_rotate زیر بخش rotation قرار دارند. نمونهٔ تنظیم:

    uci set zirgozar_gt_rotate.rotation.github_client_id='Iv1.your-public-client-id'
    uci set zirgozar_gt_rotate.rotation.github_repo='gh-tunnel'
    uci set zirgozar_gt_rotate.rotation.github_branch='main'
    uci set zirgozar_gt_rotate.rotation.github_private='1'
    uci set zirgozar_gt_rotate.rotation.github_auto_provision='0'
    uci set zirgozar_gt_rotate.rotation.github_rotate='0'
    uci set zirgozar_gt_rotate.rotation.github_timeout='15'
    uci commit zirgozar_gt_rotate
    /etc/init.d/zirgozar-gt-provision restart

برای استفاده از proxy مجاز و مورداعتماد، فقط نشانی آن را در github_proxy قرار دهید. برای bind کردن درخواست‌های GitHub به یک interface مشخص از github_interface استفاده کنید. در کنار این دو گزینه، کلاینت جدید می‌تواند تا ۸ مسیر صریح را از گزینهٔ github_paths_json دریافت کند. نوع مسیرها direct، proxy، vpn و interface هستند و هر مسیر probe و وضعیت مستقل، امتیاز، cooldown، hysteresis و recovery دارد. مسیر proxy دوردست باید HTTPS باشد؛ HTTP فقط برای proxy روی loopback مجاز است. مسیر VPN/interface روی Linux با SO_BINDTODEVICE مقید می‌شود و در صورت نبود قابلیت لازم fail-closed عمل می‌کند.

## ۴. Device Flow و اقدامات مالک حساب

1. در LuCI به بخش GitHub Tunnel بروید و یک برچسب حساب انتخاب کنید.
2. عملیات Connect را آغاز کنید.
3. کد موقت و نشانی رسمی https://github.com/login/device نمایش داده می‌شود.
4. مالک همان حساب باید وارد GitHub شود و کد را شخصاً تأیید کند.
5. سرویس با فاصلهٔ polling اعلام‌شده وضعیت مجوز را بررسی می‌کند؛ authorization_pending و slow_down خطاهای نهایی نیستند.
6. پس از تأیید، برنامه هویت حساب را از شناسهٔ عددی GitHub می‌خواند و از اتصال یک حساب تکراری با برچسب دیگر جلوگیری می‌کند.
7. اگر auto-provision فعال باشد، مخزن و فایل‌های مدیریت‌شدهٔ allowlist شده بر اساس تنظیمات ایجاد/بررسی می‌شوند.

هیچ رمز عبور یا کد MFA را در چت، لاگ یا فایل پروژه وارد نکنید. رضایت و ورود فقط باید در صفحهٔ رسمی GitHub انجام شود.

## ۵. وضعیت‌ها را یکی فرض نکنید

موارد زیر مراحل جداگانه‌اند:
- اطلاعات حساب به‌صورت محلی ذخیره شده است.
- هویت حساب از GitHub تأیید شده است.
- مخزن متعلق به همان حساب ایجاد یا پیدا شده است.
- فایل‌های مدیریت‌شده منتشر و با SHA بررسی شده‌اند.
- Secret/Variable اختیاری بررسی شده است.
- workflow فعال و قابل‌شناسایی شده است.
- dispatch مشخص به run مشخص هم‌بسته شده است.
- همهٔ jobها و مرحلهٔ نام‌برده با نتیجهٔ موفق پایان یافته‌اند.

حتی تکمیل همهٔ موارد بالا فقط کنترل‌پلین GitHub را تأیید می‌کند. این وضعیت ثابت نمی‌کند یک نشست VPN ایجاد شده یا ترافیک TCP/UDP/DNS از تونل عبور می‌کند.

## ۶. انتقال تنظیمات و tokenهای نسخهٔ PR #21

به‌روزرسانی کد، چند گزینهٔ قبلی را به تنظیمات جدید منتقل می‌کند؛ گزینه‌های جدید در صورت وجود اولویت دارند:
- provision_repo → github_repo
- provision_branch → github_branch
- provision_visibility → GT_PROVISION_VISIBILITY
- auto_provision → github_auto_provision
- provision_enable_rotation → github_rotate
- provision_state_dir → GT_PROVISION_ROOT
- github_app_client_id فقط وقتی oauth_provider برابر github_app_device_flow باشد → github_client_id
- github_paths_json به worker منتقل و در path-manager جدید parse می‌شود؛ حداکثر ۸ مسیر صریح مستقیم/proxy/VPN/interface پشتیبانی می‌شود. مسیر proxy یا interface جدید می‌تواند به‌عنوان گزینهٔ اولویت‌دار به فهرست اضافه شود. JSON نامعتبر، کلید تکراری، proxy ناامن یا تعداد بیشتر از سقف رد می‌شود.

فایل توکن قدیمی با پسوند .pair فقط وقتی وارد می‌شود که auth_provider آن صراحتاً github_app_device_flow باشد. شناسهٔ Client ID همراه حساب حفظ می‌شود. فایل مبدا حذف نمی‌شود تا امکان بازگشت وجود داشته باشد. فایل‌های مشخص‌شده به‌عنوان legacy_oauth_app به‌صورت PAT یا GitHub App استفاده نمی‌شوند و برای ادامه باید حساب از Device Flow جدید دوباره مجوزدهی شود.

دستورهای قدیمی zgz-gt-provision device-start، device-poll و refresh alias مستقیم در باینری جدید ندارند؛ رابط فعلی از zgz-gt-crypto github ... استفاده می‌کند. دستور zgz-gt-crypto github connectivity مسیرهای پیکربندی‌شده را probe و مسیر فعال و جزئیات sanitized را گزارش می‌کند. قبل از حذف اسکریپت‌ها یا فایل‌های قدیمی، مسیرهای استفادهٔ محلی خود را بررسی کنید.

## ۷. ذخیره، قطع ارتباط و ابطال دسترسی

توکن‌های محلی باید فقط در فایل‌های خصوصی با مجوز محدود ذخیره شوند و نباید در آرگومان فرایند، خروجی workflow یا لاگ چاپ شوند. عملیات Disconnect وضعیت و اعتبارنامهٔ محلی را حذف می‌کند؛ این عملیات به‌تنهایی مجوز GitHub App را از حساب GitHub ابطال نمی‌کند. برای revoke واقعی باید از تنظیمات امنیتی/برنامه‌های مجاز حساب GitHub استفاده کنید.

## ۸. محدودیت‌های تأیید

- Device Flow و provisioning در تست‌های mock بررسی شده‌اند؛ رضایت واقعی مالک حساب و API زنده هنوز BLOCKED است.
- path-manager چندمسیره در کد بازسازی شده است؛ CI نهایی روی آخرین commit هنوز باید موفق شود و رفتار واقعی روی OpenWrt و شبکهٔ سخت‌افزاری آزمایش نشده است.
- مسیر دادهٔ کامل و کلاینت نشست سمت روتر در این bundle وجود ندارد.
- QEMU system boot، نصب/ارتقای واقعی package روی OpenWrt و تست سخت‌افزار فیزیکی انجام نشده‌اند.
- بنابراین وضعیت فعلی NOT_PRODUCTION_READY است.

برای جزییات فنی انگلیسی: docs/PR21-PR23-FEATURE-PARITY.md، docs/PRODUCTION-ACCEPTANCE.md و docs/RELEASE-EVIDENCE.md.
