// Cordis extension loaded only in the ACP process owned by this seat.
// Reapply the host grant after native session hydration and report the effective policy.
const fs = require('node:fs');
const path = require('node:path');

exports.name = 'agents-room-seat-policy';
exports.inject = ['permissionPresets', 'sandboxPolicy', 'approval', 'agents'];
exports.apply = function apply(ctx) {
  ctx.on('agent/created', ({ agent }) => {
    const session = agent.session;
    ctx.permissionPresets.set(session, 'agents-seat');
    const policy = ctx.sandboxPolicy.resolve({ session });
    if (!/^[a-zA-Z0-9_-]{1,180}$/.test(session.id)) throw new Error('Invalid ACP session ID');
    const receipt = {
      id: session.id,
      mode: policy.mode,
      root: policy.workspaceRoot,
      additionalWritableRoots: policy.additionalWritableRoots || [],
      approval: ctx.approval.effectivePolicy(session),
    };
    fs.writeFileSync(path.join(process.env.AGENTS_DSH_RECEIPTS, session.id + '.json'), JSON.stringify(receipt));
  });
};
