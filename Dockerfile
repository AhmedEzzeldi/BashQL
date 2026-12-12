FROM python:3.11-slim

ENV PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    BASHQL_HOST=0.0.0.0 \
    BASHQL_PUBLIC_DEMO=1 \
    PORT=10000

WORKDIR /app
COPY . /app
RUN chmod +x /app/*.sh /app/modules/*.sh /app/tests/*.sh 2>/dev/null || true

EXPOSE 10000
CMD ["python3", "gui_app.py"]
