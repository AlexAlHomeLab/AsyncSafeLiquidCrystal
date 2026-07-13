# LCD Smart Write — справочник

## Архитектура

```
write()/print() → _queue[] (FIFO команд) → processQueue() → HD44780 DDRAM
                                                              ↑ readByte/sendByte
```

Очередь ≠ содержимое экрана. Эталон символа — из `write()`, не из очереди и не из `_buffer`.

## HD44780 Entry Mode (текущая библиотека)

```cpp
_displaymode = LCD_ENTRYLEFT | LCD_ENTRYSHIFTDECREMENT;
// LCD_ENTRYLEFT = 0x02 → I/D=1 → AC++ после read/write данных
// LCD_ENTRYSHIFTDECREMENT → S=0 → дисплей не сдвигается
```

| I/D | После read/write данных |
|-----|-------------------------|
| 1 (ENTRYLEFT) | AC++ |
| 0 (ENTRYRIGHT) | AC-- |

## Таблица операций и AC

| Шаг | Команда | AC после |
|-----|---------|----------|
| Позиционирование | `SETDDRAMADDR \| addr` | addr |
| Проверка позиции | `readByte(true)` статус | addr (не меняется) |
| Чтение символа | `readByte(false)` | addr+1 |
| Запись символа | `sendByte(ch, true)` | addr+1 |

### Типичная ошибка

```
sendByte(ch, true)     // AC = addr+1
verifyCursor(addr)     // FAIL: AC != addr
readByte(false)        // читаем не ту ячейку
```

**Правильно:**

```
sendByte(ch, true)
_waitUntil (40µs)              // не delaySafe в runtime
sendByte(SETDDRAMADDR | addr, false)
_waitUntil (40µs)
verifyCursor(addr)
actual = readByte(false)
```

### После compare-read перед write

```
actual = readByte(false)   // AC = addr+1
// писать в addr без SETDDRAMADDR — запись в ячейку addr+1!
sendByte(SETDDRAMADDR | addr, false)
verifyCursor(addr)
sendByte(ch, true)
```

## verifyCursor()

```cpp
bool verifyCursor(uint8_t expectedAddr) {
    uint8_t status = readByte(true);  // RS=0, RW=1 — только статус
    return (status & 0x7F) == expectedAddr;
}
```

- Не путать со чтением символа (`readByte(false)`, RS=1)
- Один вызов достаточен; **не** вызывать `readByte(true)` повторно перед `readByte(false)`

## Цикл обновления экрана (row, col)

```cpp
for (col = 0; col < _cols; col++) {
    addr = getAddr(row, col);
    ch = line[col];

    // compare phase — всегда с нуля, даже если прошлая ячейка «оставила» AC=addr
    setAddrAndVerify(addr);
    actual = readByte(false);
    if (actual == ch) continue;

    // write+verify phase
    for (attempt = 0; attempt < _maxRetries; attempt++) {
        setAddrAndVerify(addr);
        sendByte(ch, true);
        _waitUntil (40µs);     // WAIT_EXECUTION между фазами
        setAddrAndVerify(addr);
        if (readByte(false) == ch) break;
    }
}
```

`setAddrAndVerify(addr)` = `SETDDRAMADDR|addr` + **wait 40µs через `_waitUntil`** + `verifyCursor(addr)` (в runtime **не** `delaySafe(40)`).

**Не** оптимизировать через «AC уже на месте после read» — ISR мог сбить AC между вызовами `processQueue()`.

## DDRAM 20×4 — адреса строк

| row | offset |
|-----|--------|
| 0 | 0x00 |
| 1 | 0x40 |
| 2 | 0x14 |
| 3 | 0x54 |

Инкремент AC с col=19 **не** переходит на следующую строку — нужен явный `getAddr(row+1, 0)`.

## State machine (async)

| Состояние | Действие при входе | Выход |
|-----------|-------------------|-------|
| `SMART_SET_ADDR` | SETDDRAMADDR | → SMART_VERIFY_ADDR |
| `SMART_VERIFY_ADDR` | verifyCursor | fail→retry; ok→ next phase |
| `SMART_READ_COMPARE` | readByte(false) | eq→done; ne→SMART_WRITE |
| `SMART_WRITE` | sendByte(ch) | → WAIT 40µs |
| `SMART_VERIFY_WRITE` | SETDDRAMADDR, verify, read | eq→done; ne→retry |
| `WAIT_EXECUTION` | poll `_waitUntil` | → предыдущее |

Фазы можно кодировать в `_state` или отдельным `_smartPhase`.

## Неблокирующий CPU и ISR

### Цель

Максимально освободить ATmega2560 для ISR шаговиков и прочей работы CNC: **не блокировать** `loop()` на ожидании HD44780, разбивать smart-операции на короткие шаги с `return` из `processQueue()`.

### micros() vs delaySafe(40)

| | `delaySafe(40)` | `_waitUntil = micros() + 40` |
|--|---------------|------------------------------|
| Блокировка CPU | Да, busy-wait | Нет между вызовами |
| Минимум по даташиту | ~40 µs | ~40 µs (то же) |
| Ускорение LCD | Нет | Нет |
| Wall-clock до след. шага | ~40 µs | 40 µs + интервал до след. `processQueue()` |

Замена 40 µs на `micros()` **не ускоряет** вывод — только отдаёт CPU между шагами. Если `processQueue()` в loop раз в 1 ms, следующий символ начнётся через ~1 ms, хотя LCD готов через ~37 µs.

**AVR:** разрешение `micros()` — 4 µs; вызов ~4–8 µs. Для окна 40 µs погрешность ~10–20% — для HD44780 допустимо.

### Что уже неблокирующее (текущий .cpp)

`LCD_OP_CMD`, `LCD_OP_DATA`, `LCD_OP_SETCURSOR`, `LCD_OP_CLEAR`, `LCD_OP_HOME`:

```cpp
sendByte(data, true);
_waitUntil = micros() + 40;   // или +1520 для clear/home
_state = LCD_STATE_WAIT_EXECUTION;
return 40;
```

`WAIT_EXECUTION`:

```cpp
if (micros() < _waitUntil) return _waitUntil - micros();
_state = LCD_STATE_IDLE;
```

### Что ещё блокирует (исправить при smart write)

| Место | Проблема | ~время |
|-------|----------|--------|
| `SYNC_CELL` в `executeCommand` | `delaySafe(40)` ×3, несколько read/write за один вызов | 200–400+ µs |
| `WAIT_VERIFY` retry | `delaySafe(40)` ×2 + send | ~80+ µs |
| `fastPulseEnable` | `delaySafe(1)` ×2 на импульс EN | ~15–25 µs на `sendByte` |
| `readByte` | `delaySafe(1)` после каждого pulse | часть ~100–150 µs |
| `flush()` | `while (processQueue() >= 0)` | до опустошения очереди |
| `begin()` | `delay()` / `delayMicroseconds()` | только init — OK |

### ISR и шина LCD

`delayMicroseconds()` на AVR **не** вызывает `cli()` — ISR могут выполняться во время задержки и во время `sendByte()`.

| Контекст | CPU для ISR | Шина LCD |
|----------|-------------|----------|
| Между вызовами `processQueue()` (`_waitUntil`) | Полностью свободен | Нет обмена — безопасно |
| Внутри `sendByte()` / `readByte()` | ISR могут вклиниться | Риск битого ниббла → verify/retry |
| `delaySafe(40)` в runtime | ISR выполняются, CPU в busy-wait | Риск, если ISR трогает те же пины |

Абсолютный ноль занятости невозможен: атомарное окно одной передачи нибблов ~30–50 µs (blind write) — физика GPIO. Опционально `cli()`/`sei()` **только на один ниббл** (~5–10 µs), если ISR конкурируют за порт; иначе достаточно verify/retry без `cli()` на всю транзакцию.

### Опрос BF (busy flag) — когда не выгоден

```cpp
while (readByte(true) & 0x80);  // ждём BF=0
```

На 4-bit с RW один `readByte(true)` ~50 µs. Для записи символа (execution ~37 µs) слепые 40 µs **быстрее**, чем BF-poll. BF или редкий poll имеет смысл для `clear`/`home` (1520 µs).

### Достижение цели по режимам

| Режим | Сейчас | После полного async smart |
|-------|--------|---------------------------|
| Blind + один `processQueue()` в loop | ~80% | ~95% |
| Smart (RW) + SYNC_CELL | ~40% | ~90% |
| `flush()` в runtime | 0% | не использовать |

Blind + `processQueue()` раз за итерацию loop — **приемлемо для CNC** уже сейчас. Smart требует `_smartPhase` без `delaySafe(40)`.

### Схема CNC loop

```cpp
void loop() {
    long lcdWait = lcd.processQueue();  // один шаг, сразу return
    (void)lcdWait;
    // шаговики, кнопки, планировщик — CPU свободен между символами
}
```

`flush()` — только при старте или отладке:

```cpp
void setup() {
    lcd.begin(20, 4);
    lcd.print("Init...");
    lcd.flush();   // OK в setup
}
```

### Целевая фазовая машина (wait через micros)

Вместо `setAddrAndVerify()` с `delaySafe(40)` внутри — отдельные фазы:

| `_smartPhase` | Действие при входе | Следующее |
|---------------|-------------------|-----------|
| `SMART_SEND_ADDR` | `sendByte(SETDDRAMADDR\|addr)` | → `WAIT_EXECUTION` 40µs |
| `SMART_VERIFY_ADDR` | `verifyCursor(addr)` | ok → read/compare или write |
| `SMART_READ_COMPARE` | `readByte(false)` | eq → done |
| `SMART_WRITE` | `sendByte(ch)` | → `WAIT_EXECUTION` 40µs |
| `SMART_READDR` | `sendByte(SETDDRAMADDR\|addr)` | → `WAIT_EXECUTION` 40µs |
| `SMART_VERIFY_WRITE` | verify + `readByte(false)` | eq → done; ne → retry |

Каждая строка — **один** вызов `processQueue()`, между фазами с wait — `_waitUntil`, не `delaySafe`.

## Тайминги (4-bit)

| Операция | Минимум | В коде |
|----------|---------|--------|
| Enable pulse | >450 ns | 1µs |
| После cmd/data | >37µs | 40µs |
| clear/home | >1.52 ms | 1520µs |

## Стоимость операций (~16 MHz)

| Операция | ~время |
|----------|--------|
| `sendByte` (write) | 10µs + 40µs wait |
| `readByte(false)` | 100–150µs |
| `verifyCursor` | ~50µs (один status read) |
| Полный smart-символ (compare+write+verify) | 300–500µs |
| Skip (compare match) | 150–200µs |

Smart выгоден, если >30% символов совпадают (статусные строки CNC).

## Баг в текущем LiquidCrystalSafeAsync.cpp

`SYNC_CELL` / `WAIT_VERIFY` после `sendByte(data)` вызывают `verifyCursor(addr)` **без** предварительного `SETDDRAMADDR` — AC уже addr+1, первая verify всегда fail, лишние retry.

Строки для исправления при внедрении smart write:
- `executeCommand` case `LCD_OP_SYNC_CELL` (~591)
- `processQueue` block `LCD_STATE_WAIT_VERIFY` (~513)

## Миграция

| Было | Стало |
|------|-------|
| `_buffer` + `SYNC_CELL` | smart write в `LCD_OP_DATA_SMART` |
| `syncAll()` | не нужен |
| Эталон | символ из `write()` |

## Пины Wokwi

Без RW (только blind):
```
RS=30, EN=32, D4–D7=33–36
```

С RW:
```cpp
LiquidCrystalSafeAsync lcd(30, 31, 32, 33, 34, 35, 36);
```

Шаговики PORTA 22,24,26,28 — конфликта нет.

## Память: SafeAsync vs Standard (test.ino, Mega 2560)

Сравнение на одном скетче `examples/test/test.ino` (CNC-таймеры, marquee, 4-bit **без RW**):

| | `USE_LCD_STANDARD` | `USE_LCD_SAFE_ASYNC` | Разница |
|---|-------------------|---------------------|---------|
| Flash | 7726 | 9462 | **+1736** |
| RAM (глобальные) | 167 | 425 | **+258** |

Остальной скетч идентичен; меняется только объект `lcd` и код `processLcd()` / `flush()`.

### RAM: +258 байт — почти целиком объект `lcd`

| Компонент | Standard `LiquidCrystal` | SafeAsync |
|-----------|-------------------------|-----------|
| Пины, режим, offsets | ~20 байт | ~22 байт |
| `_buffer[4×20]` | — | **80** |
| `_queue[128]` | — | **128** |
| Кэш портов (`_rs_port`, маски, `_data_bit_masks[8]`) | — | ~33 |
| State machine + очередь | — | ~17 |
| **Итого объект `lcd`** | **~22** | **~280** |

Разница **258 байт** = `425 − 167`. Главные потребители: `_queue[128]` и `_buffer[80]` (последний планируется удалить при smart write).

### Flash: +1736 байт — async + fast GPIO

| Источник | Оценка |
|----------|--------|
| `processQueue()` / `executeCommand()` / очередь | ~800–1000 |
| Fast GPIO (`initPorts`, `sendNibble`, `fastSet*`) | ~300–400 |
| RW-код (`readByte`, `verifyCursor`, `SYNC_CELL`, `WAIT_VERIFY`) | ~400–700* |
| Скетч: `processLcd()`, `flush()`, `getErrorCount()` | ~50–100 |

\* Линкуется даже без RW-пина — см. ниже.

## `#if` вокруг RW-кода (вариант без RW)

### Почему `if (_hasRW)` не экономит Flash

`_hasRW` — поле объекта, задаётся в конструкторе. Без LTO компилятор **не выкидывает** `readByte()`, `verifyCursor()`, ветки `LCD_OP_SYNC_CELL` и `LCD_STATE_WAIT_VERIFY` в `processQueue()` / `executeCommand()` — они в одном translation unit и всегда линкуются.

Конструкторы с RW и `syncAll()` (если не вызывается) линкер с `--gc-sections` может уже убрать.

### Что даст compile-time `#if LCD_HAS_RW`

Флаг в `lcd_config.h` или `build_flags` PlatformIO (`-DLCD_HAS_RW` / `-ULCD_HAS_RW`).

| Блок | Flash (оценка) | RAM |
|------|----------------|-----|
| `readByte()` + `fastGetData()` | 150–220 | `_data_in_pin` (−2) |
| `verifyCursor()` | 25–40 | — |
| `LCD_OP_SYNC_CELL` в `executeCommand` | 100–150 | — |
| `LCD_STATE_WAIT_VERIFY` в `processQueue` | 110–160 | `_syncRow/_syncCol/_retryCount/_currentData` (−4) |
| `syncAll()` + `queuePushSyncCell()` | 0–80 | — |
| `fastSetRW()` + ветки в `sendByte()`/`begin()` | 30–60 | `_rw_port/_rw_mask` (−3) |
| `_buffer[80]` + циклы инициализации | 40–60 | **−80** |
| `_hasRW`, `_rw_pin` (опционально) | — | −2 |

**Итого для blind-сборки (без RW):**

| | Минимум | Типично | Максимум |
|---|---------|---------|----------|
| Flash | ~350 | **~500** | ~700 |
| RAM | ~85 | **~90** | ~95 |

В долях от надбавки SafeAsync: Flash **~29%** (500/1736), RAM **~35%** (90/258).

Ожидаемый результат: Flash **~8960–9100**, RAM **~335–340** (вместо 9462 / 425). До Standard останется **~1200+ Flash** — очередь и state machine.

### Что `#if` не уберёт

| Компонент | Размер | Причина |
|-----------|--------|---------|
| `_queue[128]` | 128 RAM | Async-очередь |
| `processQueue()` / `executeCommand()` | ~800–1000 Flash | Ядро async |
| `sendByte` / `sendNibble` / fast GPIO | ~300–400 Flash | Запись без RW |
| `processLcd()` / `flush()` в скетче | ~50–100 Flash | Вызовы из `loop()` |

### Реализация

1. `#if defined(LCD_HAS_RW)` в `.h` — поля `_buffer`, `_syncRow`, … только при RW.
2. В `.cpp` — `readByte`, `verifyCursor`, `syncAll`, ветки `SYNC_CELL` / `WAIT_VERIFY`.
3. В blind-сборке `sendByte()` без вызовов `fastSetRW`.
4. Альтернатива: `template<bool HasRW>` — тот же эффект, сложнее в поддержке.

Для точных цифр: две сборки PlatformIO (`megaatmega2560_debug` с/без `-DLCD_HAS_RW`) и сравнение `.map` по символам.
