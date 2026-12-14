FROM python:3.12-slim
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY patch_job ./patch_job
RUN useradd -r -u 10001 app
USER app
CMD ["python", "-m", "patch_job.main"]
