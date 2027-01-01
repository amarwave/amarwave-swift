// Prints the short part of a crash report of Apple: why, and where.
import { readFileSync } from 'node:fs';

const text = readFileSync(process.argv[2], 'utf8');
const report = JSON.parse(text.slice(text.indexOf('\n')));
console.log('CRASH', report.captureTime, JSON.stringify(report.exception), JSON.stringify(report.termination), JSON.stringify(report.asi ?? ''));
const thread = report.threads?.[report.faultingThread];
const show = (frames) => frames?.slice(0, 25).forEach((f) => console.log('   ', report.usedImages[f.imageIndex]?.name, f.symbol ?? f.imageOffset, f.symbolLocation ?? ''));
console.log('thread', thread?.name ?? thread?.queue ?? report.faultingThread); show(thread?.frames);
if (report.lastExceptionBacktrace) { console.log('exception'); show(report.lastExceptionBacktrace); }
