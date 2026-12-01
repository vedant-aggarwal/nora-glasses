' Starts the glasses bridge hidden (scheduled task "Nora Glasses Bridge" at logon).
Set sh = CreateObject("WScript.Shell")
sh.CurrentDirectory = "C:\Users\VEDANT\nora-glasses\bridge"
sh.Run """C:\Python314\pythonw.exe"" glasses_bridge.py", 0, False
