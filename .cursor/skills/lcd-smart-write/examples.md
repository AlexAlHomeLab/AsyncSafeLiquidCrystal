# LCD Smart Write — примеры

## setAddrAndVerify — логика (синхронный псевдокод)

Для отладки/понимания алгоритма. **В runtime CNC** — разбить на `SMART_SEND_ADDR` → `WAIT_EXECUTION` → `SMART_VERIFY_ADDR` (см. [reference.md](reference.md#целевая-фазовая-машина-wait-через-micros)).

```cpp
bool LiquidCrystalSafeAsync::setAddrAndVerify(uint8_t addr)
{
    sendByte(LCD_SETDDRAMADDR | addr, false);
    delaySafe(40);   // только в синхронном прототипе; в prod → _waitUntil
    return verifyCursor(addr);
}
```

## setAddrAndVerify — async (целевой runtime)

```cpp
// Фаза SMART_SEND_ADDR (один вызов processQueue):
sendByte(LCD_SETDDRAMADDR | _smartAddr, false);
_waitUntil = micros() + 40;
_state = LCD_STATE_WAIT_EXECUTION;
_smartPhase = SMART_VERIFY_ADDR;
return 40;

// WAIT_EXECUTION отработал → следующий processQueue, фаза SMART_VERIFY_ADDR:
return verifyCursor(_smartAddr) ? advanceSmartPhase() : smartWriteFailedOrRetry();
```

## CNC loop — один processQueue за итерацию

```cpp
void loop() {
    lcd.processQueue();   // не flush()
    // таймеры шаговиков, Serial, кнопки...
}
```

## executeSmartDataAtCursor — фаза сравнения

```cpp
long LiquidCrystalSafeAsync::executeSmartDataAtCursor(uint8_t data)
{
    if (!_hasRW) {
        sendByte(data, true);
        _waitUntil = micros() + 40;
        _state = LCD_STATE_WAIT_EXECUTION;
        advanceCursor();
        return 40;
    }

    uint8_t addr = getAddr(_cursorRow, _cursorCol);
    _currentData = data;
    _smartAddr = addr;

    if (!setAddrAndVerify(addr))
        return startSmartWrite(addr, data);

    uint8_t actual = readByte(false);   // AC := addr+1
    if (actual == data) {
        advanceCursor();
        return 5;
    }

    return startSmartWrite(addr, data);
}
```

## doSmartWriteAttempt — логика write+verify

Синхронный вариант; в библиотеке каждый шаг с `delaySafe(40)` заменить на фазу + `_waitUntil` (см. reference).

```cpp
long LiquidCrystalSafeAsync::doSmartWriteAttempt()
{
    if (!setAddrAndVerify(_smartAddr))
        return smartWriteFailedOrRetry();

    sendByte(_currentData, true);       // AC := addr+1
    _waitUntil = micros() + 40;         // не delaySafe(40)
    _state = LCD_STATE_WAIT_EXECUTION;
    _smartPhase = SMART_READDR;
    return 40;
    // после wait: SMART_READDR → setAddr → wait → SMART_VERIFY_WRITE
}
```

## doSmartWriteAttempt — синхронный псевдокод (отладка)

```cpp
long LiquidCrystalSafeAsync::doSmartWriteAttempt_sync()
{
    if (!setAddrAndVerify(_smartAddr))
        return smartWriteFailedOrRetry();

    sendByte(_currentData, true);
    delaySafe(40);

    if (!setAddrAndVerify(_smartAddr))
        return smartWriteFailedOrRetry();

    uint8_t actual = readByte(false);
    if (actual == _currentData) {
        advanceCursor();
        _state = LCD_STATE_IDLE;
        return 5;
    }

    return smartWriteFailedOrRetry();
}
```

## startSmartWrite — вход в write+verify

```cpp
long LiquidCrystalSafeAsync::startSmartWrite(uint8_t addr, uint8_t data)
{
    _currentData = data;
    _smartAddr = addr;
    _retryCount = 0;
    _smartPhase = SMART_SEND_ADDR;
    return processSmartPhase();   // один шаг за вызов
}
```

## smartWriteFailedOrRetry

```cpp
long LiquidCrystalSafeAsync::smartWriteFailedOrRetry()
{
    if (_retryCount < _maxRetries) {
        _retryCount++;
        return doSmartWriteAttempt();
    }
    _errorCount++;
    advanceCursor();
    _state = LCD_STATE_IDLE;
    return -1;
}
```

## write()

```cpp
size_t LiquidCrystalSafeAsync::write(uint8_t value)
{
    if (!_initialized) return 0;
    uint8_t op = _hasRW ? LCD_OP_DATA_SMART : LCD_OP_DATA;
    return queuePush(op, value) ? 1 : 0;
}
```

## НЕПРАВИЛЬНО — баг как в текущем SYNC_CELL

```cpp
// После sendByte AC = addr+1 — verifyCursor(addr) провалится!
sendByte(_currentData, true);
delaySafe(40);
if (verifyCursor(addr)) {           // BUG
    readByte(true);                  // лишний status read
    uint8_t actual = readByte(false);
}
```

## ПРАВИЛЬНО — verify после write (async)

```cpp
sendByte(_currentData, true);
_waitUntil = micros() + 40;
_state = LCD_STATE_WAIT_EXECUTION;
_smartPhase = SMART_READDR;
// следующий processQueue после wait → SETDDRAMADDR + verify + readByte(false)
```

## Цикл обновления строки (логика sketch)

```cpp
void updateRow(uint8_t row, const char *line)
{
    lcd.setCursor(0, row);
    lcd.print(line);    // каждый write → LCD_OP_DATA_SMART в очереди
    // в loop() догонять processQueue(); НЕ flush() в ISR/таймере
}
```

`setCursor(0, row)` ставит RAM-курсор; каждый smart-символ **всё равно** делает свой `SETDDRAMADDR` — не полагаемся на AC.

## Статусная строка (выгодно)

```cpp
snprintf(line3, sizeof(line3), "Rev:%3lu RPM:%4lu", rev, rpm);
lcd.setCursor(0, 3);
lcd.print(line3);
```

Большинство символов: compare match → skip write. Меняются только цифры.

## Marquee (невыгодно)

```cpp
lcd.setSmartWrite(false);
lcd.print(window);
lcd.setSmartWrite(true);
```

Все 20 позиций «другие» → 20 compare-read без экономии на write.
