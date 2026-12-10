FROM busybox:1.37
CMD ["sh", "-c", "mkdir -p /w && echo \"$GREETING from app\" > /w/index.html && httpd -f -p 8000 -h /w"]
