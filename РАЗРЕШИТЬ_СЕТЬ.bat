@echo off
chcp 866 >nul
title Beam Console - разрешение сети

net session >nul 2>&1
if errorlevel 1 goto noadmin

echo.
echo  Разрешаю игре принимать подключения с планшета...
echo.

netsh advfirewall firewall delete rule name="Beam Console" >nul 2>&1
netsh advfirewall firewall delete rule name="Beam Console port" >nul 2>&1

netsh advfirewall firewall add rule name="Beam Console" dir=in action=allow program="F:\BeamNG.drive\Bin64\BeamNG.drive.x64.exe" enable=yes profile=any protocol=any
if errorlevel 1 goto failed

netsh advfirewall firewall add rule name="Beam Console port" dir=in action=allow protocol=TCP localport=8099 enable=yes profile=any
if errorlevel 1 goto failed

netsh advfirewall firewall show rule name="Beam Console" >nul 2>&1
if errorlevel 1 goto failed
netsh advfirewall firewall show rule name="Beam Console port" >nul 2>&1
if errorlevel 1 goto failed

echo.
echo  ============================================================
echo   ГОТОВО. Сеть разрешена.
echo  ============================================================
echo.
echo  Это нужно было сделать один раз. Больше запускать не придётся.
echo.
echo  Теперь открывай игру. Адрес для планшета появится в файле
echo.
echo      F:\beanmg\current\beamconsole-address.txt
echo.
echo  и ещё раз в консоли игры - клавиша ~ .
echo.
pause
exit /b 0

:failed
echo.
echo  ============================================================
echo   НЕ ПОЛУЧИЛОСЬ
echo  ============================================================
echo.
echo  Вот что ответила Windows:
echo.
netsh advfirewall firewall show rule name="Beam Console"
echo.
echo  Пришли мне этот текст целиком.
echo.
pause
exit /b 2

:noadmin
echo.
echo  ============================================================
echo   НУЖНЫ ПРАВА АДМИНИСТРАТОРА
echo  ============================================================
echo.
echo   1. Закрой это окно.
echo   2. Нажми на файл РАЗРЕШИТЬ_СЕТЬ.bat ПРАВОЙ кнопкой мыши.
echo   3. Выбери "Запуск от имени администратора".
echo.
pause
exit /b 1
