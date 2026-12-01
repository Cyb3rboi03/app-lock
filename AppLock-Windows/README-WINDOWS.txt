AppLock for Windows 10 / 11 (Standalone Edition)
====================================================

1. Extract this ZIP folder anywhere (for example Downloads or Desktop).
2. Double-click "Install-AppLock.bat".
   - Compiles an optimized native AppLockWindows.exe using Windows' built-in
     .NET Framework compiler (no extra Python/Node/SDK downloads required).
   - Creates an "AppLock" shortcut on your Desktop & Start Menu, plus silent
     background startup when you sign in to Windows.
3. On first launch, AppLock auto-detects your PC camera:
   - If a camera is detected, enrolling 3 poses of your face is mandatory
     alongside your AppLock Password & Recovery Passphrase.
   - If no camera facility is found, Face Recognition is optional and setup
     completes in Password / PIN mode (you can plug in a webcam later).
4. Features:
   - Lock any Windows .exe app (0ms instant intercept overlay when opened)
   - Auto re-lock when an app closes or when you lock Windows (Win+L)
   - AES-256 + HMAC-SHA256 + Windows DPAPI encryption for files & folders
   - Owner-only face verification & intruder photos saved in Desktop\theft
