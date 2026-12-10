FROM python:3.12-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt \
    && useradd --no-create-home --uid 10001 --shell /usr/sbin/nologin appuser

COPY . .
# 修正（権限層）：
#  - /app（コードと設定の置き場所）は root 所有のままにし、app の権限では書き換えられないようにする
#  - 内部設定ファイルは root 所有・600 にして、app の権限（appuser）では読めないようにする
#  - app の権限で書けるのは、/app の外に作った添付の保存先だけにする
#  - app は非root（appuser）で動かす
RUN chown -R root:root /app \
    && chmod -R u=rwX,go=rX /app \
    && chmod 600 /app/config/portal.conf \
    && mkdir -p /var/lab/assets \
    && chown appuser:appuser /var/lab/assets \
    && chmod 700 /var/lab/assets

USER appuser
EXPOSE 8000
CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
