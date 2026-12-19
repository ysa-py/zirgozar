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

بستهٔ فعلی اکنون نام اجرایی قدیمی zgz-gt-provision را به‌عنوان alias همان باینری امن zgz-gt-crypto نصب می‌کند؛ موتور provisioning جداگانه یا تونل ترافیکی قدیمی احیا نشده است. فرمان‌های device-start، device-poll، provision، refresh، connectivity و version به صف پایدار و منطق فعلی هدایت می‌شوند. device-poll نیازمند label حساب است. تنظیمات job مانند نام مخزن، مسیر token، شاخه، visibility، rotation و Client ID عمومی GitHub App ذخیره می‌شوند تا worker پس از restart ادامه دهد. واردکردن PAT فقط از فایل absolute و خصوصی 0600 انجام می‌شود؛ فایل مبدا حذف نمی‌شود و توکن متفاوت مقصد overwrite نمی‌شود. تبدیل legacy_oauth_app، مسیر workflow/rotator/API سفارشی، polling مسدودکننده، refresh اجباری و refresh --update-secret پذیرفته نمی‌شود. Refresh در GitHub App فقط در state محلی انجام می‌شود؛ توکن تازه در Actions Secret نوشته نمی‌شود. فرمان zgz-gt-crypto github connectivity همهٔ مسیرهای پیکربندی‌شده را probe می‌کند. این alias به معنی وجود VPN data plane نیست.

## ۷. ذخیره، قطع ارتباط و ابطال دسترسی

توکن‌های محلی باید فقط در فایل‌های خصوصی با مجوز محدود ذخیره شوند و نباید در آرگومان فرایند، خروجی workflow یا لاگ چاپ شوند. عملیات `disconnect LABEL` فقط وضعیت و اعتبارنامهٔ محلی را حذف می‌کند و مجوز GitHub App را از GitHub ابطال نمی‌کند.

برای ابطال واقعی grant، فرمان جداگانهٔ `zgz-gt-crypto github revoke LABEL` اضافه شده است. Device Flow و Provisioning عادی فقط Client ID عمومی می‌خواهند؛ Client Secret فقط برای همین عملیات صریح revoke لازم است. فایل Secret به‌صورت پیش‌فرض باید در مسیر `/etc/zirgozar/github-app-client-secret` با مالک root و مجوز `0600` قرار بگیرد. مسیر جایگزین از متغیر `GT_GITHUB_APP_CLIENT_SECRET_FILE` تعیین می‌شود. Secret را در UCI، LuCI، آرگومان command، GitHub Actions یا لاگ قرار ندهید.

فایل را بدون قرار دادن Secret در history یا آرگومان فرایند بسازید:

```sh
install -d -m 0700 /etc/zirgozar
umask 077
printf 'GitHub App client secret (input hidden): ' >&2
IFS= read -r -s ZGZ_APP_SECRET
printf '\\n' >&2
printf '%s' "$ZGZ_APP_SECRET" > /etc/zirgozar/github-app-client-secret
unset ZGZ_APP_SECRET
chmod 0600 /etc/zirgozar/github-app-client-secret
```

سپس فرمان `zgz-gt-crypto github revoke LABEL` را با دسترسی مالک/مدیر حساب اجرا کنید. حساب باید GitHub App باشد، شناسهٔ عددی آن ثبت شده باشد و Client ID ذخیره‌شده با Client ID پیکربندی‌شده برابر باشد. فرمان برای PAT، Secret ناامن/مفقود، شناسهٔ نامنطبق یا چند label محلی برای یک هویت یکسان اجرا نمی‌شود. درخواست HTTPS فقط یک‌بار ارسال می‌شود و Redirect یا retry خودکار ندارد. فقط پاسخ قطعی HTTP 204 باعث حذف توکن و state محلی می‌شود؛ در صورت رد درخواست یا نتیجهٔ مبهم شبکه، state محلی حفظ می‌شود.

**توجه:** endpoint ابطال، grant همان GitHub App برای آن حساب را لغو می‌کند و ممکن است همهٔ توکن‌های کاربر برای همان App را باطل کند، نه فقط label انتخاب‌شده را. به همین دلیل وجود labelهای تکراری برای همان Account ID پیش از ارسال درخواست بررسی و باعث توقف عملیات می‌شود. اگر فایل Secret را آماده نکرده‌اید، از تنظیمات امنیتی حساب GitHub برای revoke توسط مالک استفاده کنید.

## ۸. محدودیت‌های تأیید

- Device Flow و provisioning در تست‌های mock بررسی شده‌اند؛ رضایت واقعی مالک حساب و API زنده هنوز BLOCKED است.
- path-manager چندمسیره در کد بازسازی شده است؛ CI نهایی روی آخرین commit هنوز باید موفق شود و رفتار واقعی روی OpenWrt و شبکهٔ سخت‌افزاری آزمایش نشده است.
- مسیر دادهٔ کامل و کلاینت نشست سمت روتر در این bundle وجود ندارد.
- QEMU system boot، نصب/ارتقای واقعی package روی OpenWrt و تست سخت‌افزار فیزیکی انجام نشده‌اند.
- بنابراین وضعیت فعلی NOT_PRODUCTION_READY است.

برای جزییات فنی انگلیسی: docs/PR21-PR23-FEATURE-PARITY.md، docs/PRODUCTION-ACCEPTANCE.md و docs/RELEASE-EVIDENCE.md.


## وضعیت CI و محدودیت‌های انتشار — ۱۹ دسامبر ۲۰۲۶

آزمون‌های رگرسیون برای alias قدیمی، Device Flow، ذخیرهٔ optionهای job، حفظ فایل PAT مبدا و جلوگیری از overwrite اضافه شده‌اند؛ اما CI مربوط به HEAD ثبت‌شده در docs/RELEASE-EVIDENCE.md هنگام ثبت هنوز queued بود و نباید قبولی آن فرض شود. مجوزدهی واقعی مالک GitHub، ساخت repository واقعی، workflow live، endpoint مستقل مجاز، دریافت session روی روتر، forward واقعی TCP/UDP/DNS، تست QEMU سیستم OpenWrt و تست روتر فیزیکی هنوز انجام نشده‌اند یا مسدود هستند. وضعیت انتشار `NOT_PRODUCTION_READY` است.


### انتقال مجوز Device Flow نیمه‌کاره از نسخهٔ قبلی

اگر قبل از ارتقا Device Flow را شروع کرده‌اید و هنوز در وضعیت pending بوده، فرمان `zgz-gt-provision device-poll --label LABEL` می‌تواند state قدیمی را به صف پایدار جدید منتقل کند؛ فقط وقتی فایل خصوصی و عمومی هر دو معتبر باشند، provider به‌طور صریح `github_app_device_flow` باشد، کد منقضی نشده باشد و endpointها همان endpointهای رسمی GitHub باشند. پس از ذخیره و بازخوانی موفق job جدید، فایل خصوصی قدیمی حاوی device code حذف می‌شود و فایل status عمومی باقی می‌ماند. در حالت خطا، OAuth App قدیمی، endpoint/workflow سفارشی یا کد منقضی‌شده، state مبدا حذف یا تبدیل نمی‌شود و باید با Device Flow جدید GitHub App مجدداً مجوزدهی کنید.

---

## به‌روزرسانی وضعیت آخرین شاخه — ۱۹ دسامبر ۲۰۲۶

آخرین commit در زمان این ثبت: `046d48694240aad949e613122e6a0fa7f132e8a7`.

- PR #23 باز و ادغام‌نشده است و ancestry مربوط به PR #22 حفظ شده است.
- ابطال grant در کد CLI و LuCI وجود دارد؛ دکمهٔ UI تأیید جداگانه می‌گیرد و Secret را به مرورگر/RPC نمی‌فرستد.
- فایل Client Secret فقط از فایل محلیِ خصوصی خوانده می‌شود. در نتیجه revoke زنده فقط با Secret و مجوز مالک حساب ممکن است.
- تست‌های fake-Git اصلاح شده‌اند؛ نتیجهٔ CI روی آخرین commit هنوز باید دریافت شود و queued/pending را نباید موفق فرض کرد.
- مسیر دادهٔ کامل سمت روتر، endpoint مستقل مجاز، عبور واقعی ترافیک، تست QEMU سیستم OpenWrt و تست فیزیکی Gale/IPQ4019 همچنان پیاده‌سازی یا تأیید نشده‌اند.

وضعیت انتشار: **NOT_PRODUCTION_READY**.
