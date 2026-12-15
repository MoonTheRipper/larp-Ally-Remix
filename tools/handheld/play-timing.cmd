@echo off
rem play.cmd with GPU timestamps on (LARP_CARD_TIMES=1): the log gives the
rem GPU's time by kind of work, to find the heaviest passes. The timestamps
rem slow the frame down, so don't compare this run's FPS with others. The
rem switch is left out of the pipeline cache key, so this starts warm.
call "%~dp0play.cmd" -Set "LARP_CARD_TIMES=1"
