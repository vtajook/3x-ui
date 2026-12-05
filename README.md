# 3x-ui Turbo Optimizer v2

بهینه‌ساز کامل سرورهای 3x-ui (پنل صنایی) برای کم کردن مصرف رم، سی‌پی‌یو و هارد و بالا بردن سرعت.

## نصب (یک خط)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh)
```

یه منو باز می‌شه: ۱ نصب، ۲ وضعیت سرور، ۳ حذف کامل. بعد از نصب یک بار `reboot` کنید.

دستورهای مستقیم (بدون منو):

| کار | دستور |
|---|---|
| نصب | `bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh) install` |
| وضعیت سرور | `bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh) status` |
| حذف کامل | `bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh) uninstall` |

## چه کارهایی می‌کند

| بخش | کار | اثر |
|---|---|---|
| Xray | `bufferSize` هر کانکشن از 512KB به 64KB، `connIdle` = 120 | مصرف رم با کاربرای زیاد خیلی کمتر |
| Xray | خاموش کردن access log (اگه هیچ کلاینتی محدودیت IP نداشته باشه) | هارد و سی‌پی‌یوی کمتر |
| دیتابیس | x-ui.db روی حالت WAL + vacuum | نوشتن روی هارد خیلی کمتر |
| Go | `GOMEMLIMIT` و `GOGC=150` برای x-ui و xray | سی‌پی‌یوی کمتر، سقف رم |
| رم | zram (رم فشرده) با zstd/lz4 | رم مؤثر بیشتر |
| شبکه | BBR + fq، بافرها، conntrack، keepalive | سرعت و پایداری بیشتر |
| کارت شبکه | RPS/RFS/XPS روی همه هسته‌ها، offload، ring buffer | پخش بار روی هسته‌ها، سرعت بیشتر |
| سرویس‌ها | غیرفعال کردن snapd، آپدیت خودکار، apport و... | رم و سی‌پی‌یوی آزاد |
| هارد | noatime، لاگ journald توی رم، پاک کردن ساعتی لاگ‌ها | نوشتن روی هارد کمتر |

## بازگردانی

گزینه‌ی «حذف کامل» همه‌ی تغییرات سیستم رو برمی‌گردونه و سرویس‌هایی که خاموش شده بودن رو دوباره روشن می‌کنه. دیتابیس x-ui خودکار برنمی‌گرده (چون ممکنه کاربر جدید اضافه شده باشه)؛ بکاپش در `/root/xui-turbo-backup-*` هست.

## سرور کانتینری

روی OpenVZ و LXC خودش تشخیص می‌ده و بخش‌هایی که به کرنل دسترسی می‌خوان (zram، کارت شبکه، اولویت پردازش) رو رد می‌کنه تا x-ui خراب نشه.

## نسخه سبک

فقط تنظیمات شبکه و لیمیت‌ها (بدون دست زدن به دیتابیس و سرویس‌ها):

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-optimizer.sh)
```
