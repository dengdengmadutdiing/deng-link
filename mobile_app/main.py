import os
from datetime import datetime, timedelta
from typing import Dict, List
from fastapi import FastAPI, WebSocket, WebSocketDisconnect, HTTPException, UploadFile, File, Form
from fastapi.middleware.cors import CORSMiddleware
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel
import pymysql
import jwt
from passlib.context import CryptContext

app = FastAPI(title="Deng Link Real-Time API")

app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

os.makedirs("uploads", exist_ok=True)
app.mount("/uploads", StaticFiles(directory="uploads"), name="uploads")

SECRET_KEY = "deng_link_secret_key_2026"
pwd_context = CryptContext(schemes=["bcrypt"], deprecated="auto")

def get_db():
    return pymysql.connect(
        host="localhost",
        user="root",
        password="",
        database="deng_link_db",
        cursorclass=pymysql.cursors.DictCursor,
        autocommit=True
    )

# Auto-create extra tables if missing
with get_db() as conn:
    with conn.cursor() as cur:
        cur.execute("""
            CREATE TABLE IF NOT EXISTS comments (
                id INT AUTO_INCREMENT PRIMARY KEY,
                post_id INT NOT NULL,
                user_id INT NOT NULL,
                content TEXT NOT NULL,
                created_at TIMESTAMP DEFAULT CURRENT_TIMESTAMP
            )
        """)

class RegisterReq(BaseModel):
    full_name: str
    phone_or_email: str
    password: str
    dob: str | None = None

class LoginReq(BaseModel):
    phone_or_email: str
    password: str

class ConnectionManager:
    def __init__(self):
        self.active: Dict[int, WebSocket] = {}

    async def connect(self, user_id: int, ws: WebSocket):
        await ws.accept()
        self.active[user_id] = ws
        with get_db() as conn:
            with conn.cursor() as cur:
                cur.execute("UPDATE users SET is_online=1 WHERE id=%s", (user_id,))

    def disconnect(self, user_id: int):
        self.active.pop(user_id, None)
        with get_db() as conn:
            with conn.cursor() as cur:
                cur.execute("UPDATE users SET is_online=0 WHERE id=%s", (user_id,))

    async def broadcast(self, message: dict):
        for ws in list(self.active.values()):
            try:
                await ws.send_json(message)
            except Exception:
                pass

manager = ConnectionManager()

@app.post("/register")
def register(req: RegisterReq):
    hashed = pwd_context.hash(req.password)
    dob_val = req.dob if req.dob else None
    with get_db() as conn:
        with conn.cursor() as cur:
            try:
                cur.execute(
                    "INSERT INTO users (full_name, phone_or_email, password_hash, dob) VALUES (%s, %s, %s, %s)",
                    (req.full_name, req.phone_or_email, hashed, dob_val)
                )
                uid = cur.lastrowid
                cur.execute("SELECT id, full_name, phone_or_email, profile_photo, residence, education, workplace, dob FROM users WHERE id=%s", (uid,))
                user = cur.fetchone()
                token = jwt.encode({"sub": str(uid)}, SECRET_KEY, algorithm="HS256")
                return {"access_token": token, "token": token, "user": user}
            except pymysql.err.IntegrityError:
                raise HTTPException(status_code=400, detail="Account already exists")

@app.post("/login")
def login(req: LoginReq):
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT * FROM users WHERE phone_or_email=%s", (req.phone_or_email,))
            user = cur.fetchone()
            if not user or not pwd_context.verify(req.password, user["password_hash"]):
                raise HTTPException(status_code=401, detail="Invalid credentials")
            token = jwt.encode({"sub": str(user["id"])}, SECRET_KEY, algorithm="HS256")
            user.pop("password_hash", None)
            return {"access_token": token, "token": token, "user": user}

@app.get("/posts")
def get_posts():
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("""
                SELECT p.*, u.full_name, u.profile_photo
                FROM posts p JOIN users u ON p.user_id = u.id
                ORDER BY p.created_at DESC
            """)
            return cur.fetchall()

@app.post("/posts")
async def create_post(user_id: int = Form(1), content: str = Form(""), post_type: str = Form("post"), file: UploadFile | None = File(None)):
    media_url = None
    if file and file.filename:
        path = f"uploads/{int(datetime.now().timestamp())}_{file.filename}"
        with open(path, "wb") as f:
            f.write(await file.read())
        media_url = f"http://127.0.0{path}"
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("INSERT INTO posts (user_id, content, media_url, post_type) VALUES (%s,%s,%s,%s)", (user_id, content, media_url, post_type))
    await manager.broadcast({"type": "new_post"})
    return {"status": "created"}

@app.post("/posts/{post_id}/like")
async def like_post(post_id: int):
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("UPDATE posts SET likes_count = likes_count + 1 WHERE id=%s", (post_id,))
    await manager.broadcast({"type": "like", "post_id": post_id})
    return {"status": "liked"}

@app.get("/users")
def get_users():
    with get_db() as conn:
        with conn.cursor() as cur:
            cur.execute("SELECT id, full_name, profile_photo, residence, is_online FROM users")
            return cur.fetchall()

@app.websocket("/ws/{user_id}")
async def websocket_endpoint(ws: WebSocket, user_id: int):
    await manager.connect(user_id, ws)
    try:
        while True:
            data = await ws.receive_json()
            await manager.broadcast(data)
    except WebSocketDisconnect:
        manager.disconnect(user_id)
