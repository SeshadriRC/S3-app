FROM python:3.12-slim

WORKDIR /app

RUN groupadd -r appgroup && useradd -r -g appgroup appuser

COPY app/requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

COPY app/main.py ./main.py
COPY app/static ./static

RUN chown -R appuser:appgroup /app
USER appuser

EXPOSE 8000

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
