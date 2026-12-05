import time

# Half a day (12h) of synthetic data ending one week ago. We anchor the end to
# midnight UTC so the window is a clean half day (noon -> midnight).
now = int(time.time())
end = (now // 86400) * 86400 - 7 * 86400  # midnight UTC, one week ago
start = end - 12 * 3600                   # 12 hours before that

series = 25000   # distinct time series
step = 30        # one sample every 30 seconds

with open("hist.om", "w") as f:
    f.write("# TYPE api_requests_total counter\n")
    for ts in range(start, end, step):
        value = (ts - start) // step
        for s in range(series):
            f.write(f"api_requests_total{{env=\"prod\",region=\"eu-west\",service=\"svc-{s%50}\",pod=\"pod-{s}\"}} {value} {ts}\n")
    f.write("# EOF\n")
