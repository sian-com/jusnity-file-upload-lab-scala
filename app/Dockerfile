FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt

COPY . .
# 脆弱性（権限層）：内部設定ファイルをだれでも読めるモード（644）のままにし、app も root 権限のまま動かしている
RUN chmod 644 /app/config/portal.conf

EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
