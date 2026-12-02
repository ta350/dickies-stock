PDFgear 起動遅延対策 S7 (exe.config に generatePublisherEvidence=false を追加)
==========================================================================
S7_Apply.bat   : 手動で適用 (管理者)
S7_Check.bat   : 適用状態の確認
S7_Remove.bat  : 元に戻す
S7_Startup.bat : GPO の「コンピューターの構成 > Windows の設定 > スクリプト > スタートアップ」に
                 PDFgear_S7_Fix.ps1 と同じフォルダに置いて登録する (PC起動時に自動で再適用)
ログ           : C:\ProgramData\PDFgearFix\PDFgear_S7_Fix.log
バックアップ   : C:\ProgramData\PDFgearFix\backup
