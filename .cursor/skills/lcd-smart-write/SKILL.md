---
name: lcd-smart-write
description: >-
  Реализует умный вывод HD44780 в LiquidCrystalSafeAsync: SETDDRAMADDR,
  verifyCursor, read/compare, write только при отличии, verify после записи,
  retry после ISR, неблокирующий CPU через micros()/_waitUntil для CNC.
  Используй при доработке LiquidCrystalSafeAsync, LCD_OP_DATA, RW-пин,
  автоинкремент AC, async LCD с CNC на ATmega2560.
---

# LCD Smart Write (LiquidCrystalSafeAsync)

## Концепция

Очередь `_queue` — буфер **команд на отправку**. Теневой `_buffer` **не нужен**.

Эталон — символ из `write()` / `print()`. Факт — чтение DDRAM через RW.

Отличия на экране: **обновление данных** или **битые данные** (ISR прервал 4-bit передачу).

## HD44780: счётчик адреса (AC)

Библиотека при `begin()` задаёт `LCD_ENTRYLEFT` (I/D=1) — **инкремент AC после read/write данных**.

| Операция | AC меняется? |
|----------|--------------|
| `SET DDRAM ADDR` (`0x80 \| addr`) | AC := addr |
| Чтение **статуса** `readByte(true)` RS=0 | **Нет** — возвращает BF + AC[6:0] |
| Чтение **данных** `readByte(false)` RS=1 | **Да** — AC++ |
| Запись **данных** `sendByte(ch, true)` | **Да** — AC++ |

**С ISR нельзя полагаться на автоинкремент между ячейками** — перед каждой read/write:
`SETDDRAMADDR` → `verifyCursor` → операция.

AC **не переносит** строку (2004: 0x00, 0x40, 0x14, 0x54) — адрес всегда через `getAddr(row, col)`.

## Алгоритм на одну ячейку

Для `addr = getAddr(row, col)`, желаемый символ `ch`:

```
// --- фаза сравнения ---
SETDDRAMADDR | addr
verifyCursor(addr)          // readByte(true), AC не меняется
actual = readByte(false)    // AC := addr+1
if (actual == ch) → advanceCursor RAM; next cell

// --- фаза записи (retry 1.._maxRetries) ---
SETDDRAMADDR | addr         // ОБЯЗАТЕЛЬНО: после read AC уже addr+1
verifyCursor(addr)
sendByte(ch, true)          // AC := addr+1
_waitUntil (40µs)            // WAIT_EXECUTION, не delaySafe
SETDDRAMADDR | addr         // ОБЯЗАТЕЛЬНО: перед verify после write
verifyCursor(addr)
actual = readByte(false)
if (actual == ch) → advanceCursor RAM; success
else → retry или _errorCount++
```

Проверка курсора — **статусный** байт, не символ. После `verifyCursor()` **не** делать лишний `readByte(true)` перед `readByte(false)`.

### Почему SETDDRAMADDR перед verify после write

После `sendByte(ch)` AC = **addr+1**. `verifyCursor(addr)` без repositioning **провалится** — это баг в текущем `SYNC_CELL` / `WAIT_VERIFY` в `.cpp`.

## Цель: неблокирующий CPU для CNC

**Задача:** максимально освободить процессор для ISR (шаговики, таймеры) — не вызывать `delaySafe()` / `delayMicroseconds()` в runtime, кроме коротких импульсов EN.

| Механизм | CPU между шагами | Шина LCD |
|----------|------------------|----------|
| `_waitUntil = micros() + N` + `return` | **Свободен** | Безопасно (нет обмена) |
| `delaySafe(40)` в `processQueue()` | Busy-wait ~40 µs | Риск при ISR на тех же пинах |
| `sendByte()` / `readByte()` | ~30–50 / ~100–150 µs занят | ISR может испортить ниббл → retry |

**«Свободен» ≠ «безопасно для LCD»:** на AVR `delayMicroseconds()` не делает `cli()`, ISR выполняются во время задержки, но вклинивание в середину 4-bit передачи — причина verify/retry.

### Правила runtime

1. **Один шаг шины** (или одна фаза smart) за вызов `processQueue()` → `return`.
2. Паузы HD44780 (40 µs / 1520 µs) — только через `_waitUntil` + `LCD_STATE_WAIT_EXECUTION`, **не** `delaySafe(40)`.
3. **`flush()`** — только init/отладка; в CNC `loop()` **один** `processQueue()` за итерацию.
4. `delaySafe(1)` в `fastPulseEnable` — допустимый минимум (~4× на `sendByte`); лучше `__delay_cycles()` / NOP.
5. Опрос **BF** вместо 40 µs на 4-bit **медленнее** (~50 µs на status read); BF — для `clear`/`home`, не для каждого символа.

Подробно: блокировки в текущем `.cpp`, micros() на AVR, схема loop: [reference.md](reference.md#неблокирующий-cpu-и-isr).

## Async state machine

Каждый шаг алгоритма — отдельный вызов `processQueue()` (прерывания между шагами разрешены):

| Состояние | Шаг |
|-----------|-----|
| `IDLE` | SETDDRAMADDR / compare read / начать write |
| `WAIT_EXECUTION` | poll `micros() < _waitUntil` (40 µs или 1520 µs) |
| `WAIT_VERIFY` | SETDDRAMADDR → verifyCursor → readByte(false) → compare |

Сохранять в volatile: `_currentData`, `_syncRow`, `_syncCol` (или addr), `_retryCount`, `_smartPhase` (enum).

**Текущий баг:** `SYNC_CELL` / retry держат `delaySafe(40)` и несколько шагов в одном вызове — при внедрении smart разбить на фазы `_smartPhase`, все wait → `_waitUntil`.

## Что менять в библиотеке

### 1. `LCD_OP_DATA_SMART` (0x08)

`write()` при `_hasRW` → `LCD_OP_DATA_SMART`, иначе → `LCD_OP_DATA`.

### 2. `advanceCursor()` — только RAM

Обновляет `_cursorCol` / `_cursorRow` по `_displaymode`. **Не заменяет** SETDDRAMADDR на следующей ячейке.

### 3. Удалить

`_buffer`, `LCD_OP_SYNC_CELL`, `syncAll()`, `queuePushSyncCell()`.

### 4. `clear()` / `home()`

Слепая команда + сброс `_cursorCol=0`, `_cursorRow=0`.

## Режимы

| Режим | Когда |
|-------|-------|
| **Smart** (RW есть) | Статусные строки, редкие изменения |
| **Blind** (без RW) | слепой `LCD_OP_DATA` |
| **Blind forced** | Marquee, >50% ячеек меняется за кадр |

## Требования

- Пин **RW** обязателен для smart
- Конструктор: `LiquidCrystalSafeAsync(rs, rw, en, d4..d7)`

## Чеклист внедрения

```
- [ ] RW в схеме и конструкторе
- [ ] LCD_OP_DATA_SMART + фазы state machine (_smartPhase)
- [ ] SETDDRAMADDR + verifyCursor перед КАЖДОЙ read/write
- [ ] SETDDRAMADDR перед verify ПОСЛЕ write (не verifyCursor(addr) сразу после sendByte)
- [ ] Нет лишнего readByte(true) после verifyCursor
- [ ] advanceCursor() только в RAM; следующая ячейка — снова SETDDRAMADDR
- [ ] _buffer, SYNC_CELL, syncAll удалены
- [ ] getErrorCount() при провале retry
- [ ] Нет delaySafe(40) в runtime — только _waitUntil + WAIT_EXECUTION
- [ ] Один шаг/фаза на вызов processQueue(); без flush() в CNC loop
- [ ] loop(): один processQueue() + шаговики/прочая работа
```

## Антипаттерны

- **Не** полагаться на AC++ между ячейками при ISR
- **Не** verifyCursor(addr) сразу после sendByte — AC уже addr+1
- **Не** сравнивать с очередью или `_buffer`
- **Не** `cli()` на всю транзакцию — достаточно коротких send + SETDDRAMADDR между шагами
- **Не** `delaySafe(40)` в `executeCommand` / smart-фазах — только `_waitUntil`
- **Не** `flush()` в рабочем цикле CNC — блокирует до опустошения очереди
- **Не** несколько sendByte/readByte подряд без return между вызовами `processQueue()`

## Память (кратко)

На `test.ino` (Mega 2560, без RW): SafeAsync **+1736 Flash**, **+258 RAM** vs Standard. Почти вся RAM — объект `lcd` (`_queue[128]` + `_buffer[80]` + кэш портов). Runtime `if (_hasRW)` Flash **не** режет; compile-time `#if LCD_HAS_RW` для blind-сборки даёт **~500 Flash / ~90 RAM** (~29% / ~35% надбавки). Очередь и `processQueue` остаются. Подробная разбивка: [reference.md](reference.md#память-safeasync-vs-standard-testino-mega-2560).

## Дополнительно

- Неблокирующий CPU, micros(), ISR, BF, CNC loop: [reference.md](reference.md#неблокирующий-cpu-и-isr)
- Даташит AC, тайминги, баг текущего кода, память Flash/RAM: [reference.md](reference.md)
- Фрагменты .cpp: [examples.md](examples.md)
