# HW9 web server image. Built by Cloud Build (setup.sh), so it is linux/amd64
# like the GKE nodes even though the laptop is arm64.
FROM python:3.12-slim

WORKDIR /app
COPY requirements.txt .
RUN pip install --no-cache-dir -r requirements.txt
COPY main.py .

# BUCKET / TOPIC / PROJECT_ID are set on the Deployment by setup.sh
ENV PYTHONUNBUFFERED=1 PORT=8080
EXPOSE 8080
USER nobody
CMD ["python", "main.py"]
