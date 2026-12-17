# موتور تطبیقی zgz-brain

موتور تطبیقی یک برنامه کوچک و محلی برای زیرگذر است. این برنامه مدل زبانی یا سرویس ابری نیست. یک مدل آماری کوچک و قواعد قطعی دارد و به طور پیش‌فرض خاموش است. هیچ بخشی از زیرگذر به آن وابسته نیست.

## نصب و فعال‌سازی

- بسته زیرگذر برنامه را فقط روی هدف‌هایی نصب می‌کند که ساخت static musl برایشان انجام شده باشد. اگر برنامه نصب نباشد، بسته و صفحه‌های وب عادی کار می‌کنند.
- تنظیم‌ها در بخش `brain` در فایل `/etc/config/zirgozar` هستند. مقدار `enabled` به طور پیش‌فرض `0` است.
- `safe_mode=1` تغییرهای تطبیقی را متوقف می‌کند و دسترسی مدیریت محلی را حفظ می‌کند.

## صفحه وب

صفحه «موتور تطبیقی» در مسیر زیر است:

`/cgi-bin/luci/admin/services/zirgozar/brain`

این صفحه وضعیت شبکه، اطمینان مدل، مسیرهای کاندید، آخرین کاوش و دروازه ایمنی را نشان می‌دهد. سه دکمه دارد: اجرای کاوش، ورود به حالت ایمن، پاک کردن یادگیری. همه از روش احراز هویت‌شده rpcd استفاده می‌کنند.

## کاوش‌ها

- بدون هدف تنظیم‌شده هیچ بسته‌ای فرستاده نمی‌شود.
- هدف‌ها را در UCI تنظیم کنید: `probe_tcp_targets`، `probe_tls_targets`، `probe_udp_targets`، `probe_dns_server`، `probe_dns_name`، `probe_dns_expected`.
- هر کاوش زمان محدود، سقف تلاش، محدودیت نرخ و حجم محدود دارد. فقط نقطه‌هایی را تست کنید که اجازه تست آن‌ها را دارید.

## سرویس پس‌زمینه اختیاری

سرویس `zirgozar-brain` در `/etc/init.d/zirgozar-brain` هست ولی به طور پیش‌فرض فعال نیست. فقط وقتی برنامه نصب باشد و `brain.enabled=1` باشد اجرا می‌شود. اگر `enabled=0` باشد هیچ پردازه‌ای اجرا نمی‌شود. هر دور تنظیم‌ها را از UCI می‌خواند، در حالت ایمن کاوش نمی‌کند، فاصله کاوش را رعایت می‌کند و فقط به هدف‌های تنظیم‌شده کاوش می‌کند.

برای فعال کردن:

```sh
/etc/init.d/zirgozar-brain enable
/etc/init.d/zirgozar-brain start
```

## عیب‌یابی و ابزارها

- `zgz-brain doctor --json`: بررسی تنظیم‌ها، مجوز پوشه حالت، اعتبار snapshot، حالت ایمن و هدف‌های کاوش. هیچ بسته‌ای نمی‌فرستد و UCI را تغییر نمی‌دهد.
- `zgz-brain quick-fix --json`: فقط اصلاح‌های محلی امن: ساخت یا خصوصی‌کردن پوشه حالت (0700)، حذف فایل موقت باقی‌مانده و کنار گذاشتن snapshot خراب با پسوند `.corrupt` (مجوز 0600). snapshot اصلی پاک نمی‌شود.
- `zgz-brain snapshot --out PATH` و `zgz-brain restore --from PATH`: ذخیره و بازگردانی snapshot با چک‌سام. فایل خراب رد می‌شود.
- `zgz-brain support-bundle --json`: گزارش محلی بدون رمز و توکن برای پشتیبانی.
- دو روش rpcd هم اضافه شد: `doctor` و `quick-fix`.

## محدودیت‌ها

- سرویس procd فقط روی میزبان با `sh -n` بررسی نحوی شده و روی OpenWrt واقعی اجرا نشده است.
- اندازه‌گیری روی روتر واقعی، شبیه‌ساز QEMU و شبکه واقعی ایران انجام نشده است.
- خروجی شبیه‌ساز فرض‌های مهندسی است و اندازه‌گیری شبکه واقعی نیست.
- مقایسه DNS با DoH/DoT، تحلیل کامل QUIC و به‌روزرسانی امضاشده داده جغرافیایی هنوز پیاده نشده است.

## دستورها

```sh
zgz-brain status --json
zgz-brain explain
zgz-brain probe --json
zgz-brain safe-mode
zgz-brain reset
zgz-brain export
zgz-brain daemon --once --json
zgz-brain doctor --json
zgz-brain quick-fix --json
zgz-brain snapshot --out /tmp/brain.snap
zgz-brain restore --from /tmp/brain.snap
zgz-brain support-bundle --json
zgz-brain simulate --seeds 50
```

جزئیات بیشتر در `zgz-brain/README.md` و `AUDIT-REPORT.md` و `STATUS.md` است.
