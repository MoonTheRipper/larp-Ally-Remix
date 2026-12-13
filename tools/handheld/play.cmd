@echo off
rem Play with this fork's own build (target\release\larp.exe), Series S
rem profile, intro skipped. It keeps its own pipeline cache and a copy of
rem the saves under %LOCALAPPDATA%\larp-ally-dev, and reads the title's
rem location from game_dir.env at the repo root. When the game closes, its
rem logs are kept, with every path from game_dir.env hidden, in
rem %LOCALAPPDATA%\larp-ally-dev\runs\<date-time>\scrubbed.
rem
rem Keep the environment the same between sessions: a LARP_* variable that
rem the pipeline cache's key includes makes the next start compile again.
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0run-game.ps1" -LarpArgs "-- -skipToIIS" %*
rem Keep the window open on a failure so its message can be read.
if errorlevel 1 pause
