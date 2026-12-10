FROM python:3.12-slim

WORKDIR /app

RUN groupadd -r -g 10001 appgroup && useradd -r -u 10001 -g appgroup appuser

# Copy and install dependencies before app source so code edits reuse the cached pip layer.
COPY app/requirements.txt ./
RUN pip install --no-cache-dir -r requirements.txt

# Copy runtime files explicitly: omits app/test_main.py from the image and
# keeps static/ as a subdirectory (Docker COPY flattens directory contents into ./).
COPY app/main.py ./main.py
COPY app/static ./static

RUN chown -R appuser:appgroup /app
USER 10001:10001

EXPOSE 8000

CMD ["uvicorn", "main:app", "--host", "0.0.0.0", "--port", "8000"]
