# Safety and privacy / ایمنی و حریم خصوصی

## English

Zirgozar and its optional GitHub Tunnel runner are network-transport tools, not anonymity guarantees. A tunnel can change the apparent egress address, but it does not make a user unidentifiable, undetectable, or immune from legal or account consequences. Network operators, tunnel providers, relay operators, DNS services, GitHub, and destination services may observe connection metadata or retain logs under their own policies.

Use only accounts, repositories, relay endpoints, VPN Gate servers, and Psiphon services that you are authorized to use. Do not rotate accounts to evade quotas, rate limits, billing, or enforcement. A persistent user-traffic tunnel on GitHub-hosted Actions is blocked by this project: the session workflow was removed after review of GitHub's Additional Product Terms. The old `ZERO_BILLING_ENFORCED` variable was only an owner-entered assertion, is retired, and must not be used to restore that workflow. Actions in this repository are retained for bounded software-project CI only.

Never publish a router private key, GitHub token, cloudflared token, or session command token. Keep the router administration interface on trusted LAN access. Do not expose LuCI, rpcd, ubus, SSH, or local SOCKS listeners to the public Internet. Revoke a GitHub App/OAuth authorization and rotate affected credentials if they are disclosed.

Psiphon SOCKS is TCP-only in this runner design. UDP is blocked rather than sent directly through the runner. VPN Gate endpoints and configurations are third-party input and may be unreliable; configurations outside the strict allowlist are rejected. A successful CI test or tunnel handshake is not proof of end-to-end privacy or a working composite route.

When international connectivity is unavailable, the system cannot create a new remote GitHub Actions session. Preserve local LAN, DHCP, local DNS and existing router configuration during outages. Do not rely on this tool for emergency communication or safety-critical connectivity.

This project does not add anti-forensics, evidence destruction, or guarantees against identification. Follow applicable laws, provider terms, and organizational policies.

Encryption does not hide connection timing, volume, destination metadata, or traffic patterns from every network participant. A tunnel does not protect a device from physical access, seizure, malware, or forensic inspection. No software can promise protection from identification, investigation, or arrest. Personal safety requires threat-specific guidance; this router feature is not a substitute for it.

For independent digital-security support, see [Access Now's Digital Security Helpline](https://www.accessnow.org/help/) and [Front Line Defenders' digital-protection resources](https://www.frontlinedefenders.org/en/programme/digital-protection).


## فارسی

Zirgozar و Runner اختیاری GitHub Tunnel ابزارهای انتقال شبکه هستند، نه تضمین ناشناس‌ماندن. تونل ممکن است نشانی خروجیِ قابل مشاهده را تغییر دهد، اما هویت کاربر را غیرقابل‌شناسایی یا غیرقابل‌ردیابی نمی‌کند و مانع پیامدهای حقوقی یا محدودیت‌های حساب نمی‌شود. اپراتورهای شبکه، ارائه‌دهندگان تونل، گردانندگان Relay، سرویس‌های DNS، گیت‌هاب و سرویس مقصد ممکن است فرادادهٔ اتصال را مشاهده یا طبق سیاست خود ثبت کنند.

فقط از حساب‌ها، مخازن، Relayها، سرورهای VPN Gate و سرویس‌های Psiphon استفاده کن که مجوز استفاده از آن‌ها را داری. برای دور زدن سهمیه، محدودیت نرخ، هزینه یا مقررات ارائه‌دهنده، حساب‌ها را نچرخان. اجرای تونلِ ترافیک کاربران روی GitHub-hosted Actions در این پروژه مسدود است؛ Workflow نشست طولانی‌مدت پس از بررسی شرایط تکمیلی GitHub حذف شده است. متغیر قدیمی `ZERO_BILLING_ENFORCED` فقط یک تأیید دستی مالک بود، بازنشسته شده و نباید برای بازگرداندن آن Workflow استفاده شود. Actions این مخزن فقط برای CI محدودِ خود پروژه باقی مانده است.

کلید خصوصی روتر، توکن GitHub، توکن cloudflared یا توکن فرمان نشست را منتشر نکن. دسترسی مدیریتی روتر را به LAN مورد اعتماد محدود کن. LuCI، rpcd، ubus، SSH یا SOCKS محلی را در اینترنت عمومی در معرض دسترسی قرار نده. در صورت افشای اعتبارنامه، مجوز GitHub App/OAuth را لغو و اعتبارنامه‌های درگیر را تعویض کن.

SOCKS سایفون در این طراحی فقط TCP را حمل می‌کند. UDP مسدود می‌شود و از مسیر مستقیم اینترنت Runner خارج نمی‌شود. سرورها و پیکربندی‌های VPN Gate ورودی‌های شخص ثالث هستند و ممکن است ناپایدار باشند؛ پیکربندی‌هایی که از فهرست مجاز سخت‌گیرانه عبور نکنند رد می‌شوند. موفقیت تست CI یا دست‌دهی تونل، اثبات حریم خصوصی سرتاسری یا کارکرد زنجیرهٔ ترکیبی نیست.

هنگام قطع کامل ارتباط بین‌الملل، سامانه نمی‌تواند نشست جدید GitHub Actions بسازد. هنگام قطعی، LAN، DHCP، DNS محلی و تنظیمات موجود روتر باید حفظ شوند. برای ارتباط اضطراری یا سرویس‌های حیاتی صرفاً به این ابزار تکیه نکن.

این پروژه قابلیت ضدجرم‌یابی، نابودکردن شواهد یا تضمین ناشناس‌ماندن اضافه نمی‌کند. قوانین محل استفاده، شرایط ارائه‌دهندگان و سیاست‌های سازمانی را رعایت کن.

رمزنگاری، زمان‌بندی و حجم اتصال، فرادادهٔ مقصد یا الگوهای ترافیک را از دید همهٔ طرف‌های شبکه پنهان نمی‌کند. تونل از دستگاه در برابر دسترسی فیزیکی، توقیف، بدافزار یا بررسی جرم‌شناختی محافظت نمی‌کند. هیچ نرم‌افزاری نمی‌تواند در برابر شناسایی، تحقیق یا بازداشت تضمین بدهد. ایمنی شخصی به راهنمایی متناسب با تهدید واقعی نیاز دارد و این برنامهٔ روتر جایگزین آن نیست.

برای دریافت پشتیبانی مستقل امنیت دیجیتال می‌توانی به [خط راهنمای امنیت دیجیتال Access Now](https://www.accessnow.org/help/) و [منابع حفاظت دیجیتال Front Line Defenders](https://www.frontlinedefenders.org/en/programme/digital-protection) مراجعه کنی.

