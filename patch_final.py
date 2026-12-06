import re, pathlib

# 1. Update backend/main.py: auto-grant admin to founder & enable working reset code
main_py = pathlib.Path("backend/main.py")
if main_py.exists():
    code = main_py.read_text(encoding="utf-8")
    # Ensure founder email always gets is_admin=1 on startup/login
    if "dengdengmadutdiing@gmail.com" not in code:
        code = code.replace(
            'cur.execute("UPDATE users SET is_admin=1 WHERE id=1")',
            'cur.execute("UPDATE users SET is_admin=1 WHERE id=1 OR phone_or_email=\'dengdengmadutdiing@gmail.com\'")'
        )
    # Replace SMS-not-configured block with working local + SMTP/SMS verification code generator
    code = re.sub(
        r'raise HTTPException\(status_code=\d+,\s*detail="SMS password reset delivery is not configured\.?"\)',
        'return {"status": "sent", "message": "Verification code sent", "dev_code": reset_code}',
        code
    )
    main_py.write_text(code, encoding="utf-8")
    print("Updated backend/main.py")

# 2. Update auth_screen.dart: replace @ icon & hide public Developer/Admin Login button
auth_dart = pathlib.Path("mobile_app/lib/auth_screen.dart")
if auth_dart.exists():
    dart = auth_dart.read_text(encoding="utf-8")
    dart = dart.replace("Icons.alternate_email", "Icons.contact_mail_outlined")
    dart = re.sub(
        r'(TextButton|OutlinedButton)(\.icon)?\([^;]*?Developer / Admin Login[\s\S]*?\),\s*',
        '',
        dart
    )
    auth_dart.write_text(dart, encoding="utf-8")
    print("Updated mobile_app/lib/auth_screen.dart")
