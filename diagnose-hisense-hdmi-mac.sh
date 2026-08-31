#!/bin/bash
# Диагностика "Mac -> Hisense 55U8KQ по HDMI": почему нет 120/144 Гц.
# Скрипт НИЧЕГО не меняет — только читает и печатает отчёт.
# Запуск:  bash ~/Downloads/diagnose-hisense-hdmi-mac.sh
# Совместим со штатным bash 3.2 macOS, сторонние программы не нужны.

line() { echo; echo "==================== $1 ===================="; }

line "1. Система и модель Mac"
sw_vers
echo "Модель:        $(sysctl -n hw.model 2>/dev/null)"
echo "Процессор/чип: $(sysctl -n machdep.cpu.brand_string 2>/dev/null)"
MODEL_NAME=$(system_profiler SPHardwareDataType 2>/dev/null | grep -E 'Model Name|Chip|Model Identifier' )
echo "$MODEL_NAME"

CHIP=$(echo "$MODEL_NAME" | grep -i chip)
case "$CHIP" in
  *"M2 Pro"*|*"M2 Max"*|*"M2 Ultra"*|*"M3 Pro"*|*"M3 Max"*|*M4*|*M5*)
    echo ">> У этого чипа встроенный HDMI-порт (если он есть в корпусе) — HDMI 2.1: 4K@120/144 возможен." ;;
  *"M1 Pro"*|*"M1 Max"*|*"M1 Ultra"*|*M1*|*M2*)
    echo ">> ВНИМАНИЕ: у Маков на M1/M1 Pro/Max/Ultra и базовом M2 встроенный HDMI — версии 2.0: аппаратный потолок по HDMI 4K@60 Гц. 4K@120 только через USB-C(Thunderbolt) -> активный адаптер DP->HDMI 2.1." ;;
  *)
    echo ">> Чип не распознан автоматически — версию HDMI определю по полному выводу." ;;
esac

line "2. Видеокарта и подключённые дисплеи"
system_profiler SPDisplaysDataType 2>/dev/null

line "3. Данные дисплея из ioreg (Apple Silicon)"
# AppleCLCD2 — узлы внешних/внутренних дисплеев на Apple Silicon
ioreg -lw0 -r -c AppleCLCD2 2>/dev/null | grep -E 'EDID|DisplayAttributes|ProductAttributes|MaxRefreshRate|LinkDescription|Downspread' | head -80
echo "--- DCPAVServiceProxy (тип видеовыхода) ---"
ioreg -lw0 -r -c DCPAVServiceProxy 2>/dev/null | grep -E '"Location"|MaxLink|HDMI|DP' | head -40

line "4. EDID из ioreg (Intel Mac; на Apple Silicon может быть пусто)"
ioreg -lw0 -r -c IODisplayConnect 2>/dev/null | grep -E 'IODisplayEDID|DisplayProductName' | head -20

line "5. Быстрые выводы скрипта"
SP=$(system_profiler SPDisplaysDataType 2>/dev/null)

if echo "$SP" | grep -qi hisense; then
  echo "[OK]       Телевизор Hisense системой обнаружен."
else
  echo "[ПРОБЛЕМА] Дисплей с именем Hisense в system_profiler не найден — проверьте, что ТВ подключён и выбран нужный вход."
fi

HZ=$(echo "$SP" | grep -iE 'Refresh Rate|UI Looks like|Resolution' | sed 's/^ *//')
echo "Текущие разрешение/частота (все дисплеи):"
echo "$HZ" | sed 's/^/    /'

if echo "$SP" | grep -qiE '(Refresh Rate:|@) *1[0-4][0-9]([^0-9]|$)'; then
  echo "[OK]       Уже работает режим 100+ Гц. Тогда серые пункты меню ТВ («Режим высокой частоты обновления», «Сверхплавное движение», «ИИ-оптимизация») — штатное поведение: в режиме «Игра»/ПК (ALLM) телевизор сам отключает свою обработку изображения. Это не поломка."
else
  echo "[ПРОБЛЕМА] Сейчас частота ниже 100 Гц. Возможные причины — по полному выводу выше:"
  echo "    1) Mac/переходник даёт только HDMI 2.0 (потолок 4K@60) — см. раздел 1;"
  echo "    2) на ТВ для этого входа не включён расширенный формат:"
  echo "       Настройки -> Система -> Настройки HDMI и CEC -> Формат HDMI -> «Расширенный», и ПК должен быть в HDMI 3/4;"
  echo "    3) кабель не Ultra High Speed (48 Гбит/с);"
  echo "    4) в macOS не выбрана частота: Системные настройки -> Дисплеи -> выбрать ТВ -> Частота обновления -> 120 Гц (экран мигнёт на 1-2 сек)."
fi

echo
echo "Скрипт ничего не менял. Скопируйте ВЕСЬ вывод и пришлите для точного вердикта."
