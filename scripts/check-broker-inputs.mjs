// review-broker.sh install runs this on snapshots of the operator's files before anything changes:
//   node check-broker-inputs.mjs <policy-repo-file> <build-origins-file> <review-policy-repo-file>
// It applies the broker's own startup validators and never prints what the files contain.
import { readFileSync } from 'node:fs';
import { loadBuildOrigins } from './build-source-access.mjs';
import { configurePolicy, configureReviewPolicy } from './review-source-access.mjs';

try {
  const [policyFile, originsFile, reviewPolicyFile] = process.argv.slice(2);
  // Exactly one trailing newline is the file's terminator; anything else is part of the value and is refused.
  configurePolicy(readFileSync(policyFile, 'utf8').replace(/\n$/, ''));
  configureReviewPolicy(readFileSync(reviewPolicyFile, 'utf8').replace(/\n$/, ''));
  loadBuildOrigins(originsFile);
} catch {
  process.stderr.write('check-broker-inputs: invalid policy repository, review policy repository or build origins\n');
  process.exitCode = 1;
}
