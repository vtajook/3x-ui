# 3x-ui Turbo Optimizer

بهینه‌ساز کامل سرورهای 3x-ui (پنل صنایی) برای کم کردن مصرف رم، سی‌پی‌یو و هارد و بالا بردن سرعت.

## نصب (یک خط)

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-turbo.sh)
```

بعدش یک بار `reboot` کنید.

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

از همه‌چیز بکاپ گرفته می‌شود در `/root/xui-turbo-backup-*`. برای برگرداندن دیتابیس:

```bash
systemctl stop x-ui && cp /root/xui-turbo-backup-*/x-ui.db /etc/x-ui/x-ui.db && systemctl start x-ui
```

## نسخه سبک

فقط تنظیمات شبکه و لیمیت‌ها (بدون دست زدن به دیتابیس و سرویس‌ها):

```bash
bash <(curl -Ls https://raw.githubusercontent.com/vtajook/3x-ui/main/xui-optimizer.sh)
```
