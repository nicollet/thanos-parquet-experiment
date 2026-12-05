import time
end = int(time.time()) - 10800  # 3 hours ago, to be away from timeseries in HEAD.
start = end - (24 * 3600)
with open("hist.om", "w") as f:
    f.write("# TYPE api_requests_total counter\n")
    for ts in range(start, end, 30):  # every 30 seconds
        for s in range(25000):  # 25k timeseries
            f.write(f"api_requests_total{{env=\"prod\",region=\"eu-west\",service=\"svc-{s%50}\",pod=\"pod-{s}\"}} {(ts-start)//30} {ts}\n")
    f.write("# EOF\n")
