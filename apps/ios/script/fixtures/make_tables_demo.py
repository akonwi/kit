#!/usr/bin/env python3
"""Makes a folder of tables for script/test_tables.sh: a short CSV with a
value on two lines, a wide TSV of a few hundred rows, and a CSV that won't
parse.

    python3 apps/ios/script/fixtures/make_tables_demo.py /tmp/kit-ios-tables
"""
import os
import random
import sys

folder = sys.argv[1] if len(sys.argv) > 1 else "/tmp/kit-ios-tables"
os.makedirs(folder, exist_ok=True)

with open(os.path.join(folder, "orders.csv"), "w", newline="") as out:
    out.write("Order,Units,Notes\n")
    out.write('A-105,2,"Deliver after 4,\nuse west door"\n')
    out.write("A-104,10,Backorder\n")
    out.write("A-106,24,Ready\n")

random.seed(7)
regions = ["NE", "SW", "EU", "APAC"]
statuses = ["Ready", "Backorder", "Hold for QA", ""]
columns = ["Order", "Customer", "Region", "Units", "Price", "Status"] + [f"Week {n}" for n in range(1, 25)]
with open(os.path.join(folder, "wide.tsv"), "w", newline="") as out:
    out.write("\t".join(columns) + "\n")
    for row in range(1, 301):
        values = [f"B-{row:05d}", f"Customer {random.randint(100, 4000)}", random.choice(regions),
                  str(random.randint(1, 500)), f"{random.uniform(5, 999):.2f}", random.choice(statuses)]
        values += [str(random.randint(0, 90)) for _ in range(24)]
        out.write("\t".join(values) + "\n")

with open(os.path.join(folder, "broken.csv"), "w", newline="") as out:
    out.write('Order,Units,Notes\nA-104,10,Backorder\nA-105,2,"Deliver after 4,\nuse west door\nA-106,24,Ready\n')
