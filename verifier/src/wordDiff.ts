interface Segment { value: string; changed: boolean }

function tokenize(value: string): string[] {
    return value.match(/\s+|[^\s]+/gu) ?? [];
}

function append(segments: Segment[], value: string, changed: boolean) {
    if (!value) return;
    const last = segments[segments.length - 1];
    if (last?.changed === changed) last.value += value;
    else segments.push({ value, changed });
}

export function wordDiff(before: string, after: string): { before: Segment[]; after: Segment[] } {
    const left = tokenize(before);
    const right = tokenize(after);
    const oldSegments: Segment[] = [];
    const newSegments: Segment[] = [];
    let prefix = 0;
    while (prefix < Math.min(left.length, right.length) && left[prefix] === right[prefix]) prefix += 1;
    let leftEnd = left.length;
    let rightEnd = right.length;
    while (leftEnd > prefix && rightEnd > prefix && left[leftEnd - 1] === right[rightEnd - 1]) {
        leftEnd -= 1;
        rightEnd -= 1;
    }
    const unchangedPrefix = left.slice(0, prefix).join('');
    append(oldSegments, unchangedPrefix, false);
    append(newSegments, unchangedPrefix, false);

    const rows = leftEnd - prefix + 1;
    const columns = rightEnd - prefix + 1;
    if (rows * columns > 65_536) {
        append(oldSegments, left.slice(prefix, leftEnd).join(''), true);
        append(newSegments, right.slice(prefix, rightEnd).join(''), true);
    } else {
        const table = new Uint16Array(rows * columns);
        for (let row = rows - 2; row >= 0; row -= 1) {
            for (let column = columns - 2; column >= 0; column -= 1) {
                const offset = row * columns + column;
                table[offset] = left[prefix + row] === right[prefix + column]
                    ? table[offset + columns + 1] + 1
                    : Math.max(table[offset + columns], table[offset + 1]);
            }
        }
        let row = 0;
        let column = 0;
        while (row < rows - 1 || column < columns - 1) {
            if (row < rows - 1 && column < columns - 1 && left[prefix + row] === right[prefix + column]) {
                append(oldSegments, left[prefix + row], false);
                append(newSegments, right[prefix + column], false);
                row += 1;
                column += 1;
            } else if (row < rows - 1 && (column === columns - 1 || table[(row + 1) * columns + column] >= table[row * columns + column + 1])) {
                append(oldSegments, left[prefix + row], true);
                row += 1;
            } else {
                append(newSegments, right[prefix + column], true);
                column += 1;
            }
        }
    }
    const unchangedSuffix = left.slice(leftEnd).join('');
    append(oldSegments, unchangedSuffix, false);
    append(newSegments, unchangedSuffix, false);
    return { before: oldSegments, after: newSegments };
}
