@echo off
rem PDFgear 起動遅延対策 S1: 発行元証明書の失効確認をOFFにする (ユーザー単位)
rem 管理者権限は不要です。PDFgear を使うユーザーでダブルクリックしてください。
setlocal
echo ============================================================
echo  PDFgear 起動遅延対策 S1 (失効確認OFF) を適用します
echo  対象ユーザー: %USERDOMAIN%\%USERNAME%
echo ============================================================
reg add "HKCU\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing" /v State /t REG_DWORD /d 0x23e00 /f
if errorlevel 1 (
  echo.
  echo [失敗] 設定できませんでした。
) else (
  echo.
  echo [完了] 設定しました。PDFgear を起動して確認してください。
)
echo.
echo [現在の設定]
reg query "HKCU\Software\Microsoft\Windows\CurrentVersion\WinTrust\Trust Providers\Software Publishing" /v State
echo.
echo ※ 0x23e00 = 失効確認OFF (対策適用) / 0x23c00 = 既定 (元の状態)
echo ※ この設定は「今ログオンしているユーザー」だけに反映されます。
echo.
pause
