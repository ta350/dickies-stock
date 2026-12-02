@echo off
rem PDFgear 起動遅延対策 S1 を元に戻す (失効確認を既定のONに戻す)
rem 管理者権限は不要です。対策を適用したユーザーでダブルクリックしてください。
setlocal
echo ============================================================
echo  PDFgear 起動遅延対策 S1 を元に戻します (既定値 0x23c00)
echo  対象ユーザー: %USERDOMAIN%\%USERNAME%
echo ============================================================
reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing" /v State /t REG_DWORD /d 0x23c00 /f
if errorlevel 1 (
  echo.
  echo [失敗] 元に戻せませんでした。
) else (
  echo.
  echo [完了] 元に戻しました。
)
echo.
echo [現在の設定]
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing" /v State
echo.
echo ※ 0x23e00 = 失効確認OFF (対策適用) / 0x23c00 = 既定 (元の状態)
echo ※ この設定は「今ログオンしているユーザー」だけに反映されます。
echo.
pause
