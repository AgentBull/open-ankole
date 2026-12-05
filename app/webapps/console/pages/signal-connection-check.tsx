import { Button } from '@ankole/uikit/components/button'
import { cn } from '@ankole/uikit/lib/utils'
import { useMutation } from '@tanstack/react-query'
import { useTranslation } from 'react-i18next'
import { requestErrorMessage } from '../../common/request-errors'
import { ankoleWebSignalBindingControllerCheckConnectionMutation } from '../api/generated/@tanstack/react-query.gen'

export function SignalConnectionCheck({ agentUID, bindingName }: { agentUID: string; bindingName: string }) {
  const { t } = useTranslation()
  const check = useMutation(ankoleWebSignalBindingControllerCheckConnectionMutation())
  const report = check.data
  const missingScopes = report?.missing_scopes
  const hasMissingScopes = Boolean(missingScopes?.length)

  return (
    <div className="grid gap-3 rounded-lg border border-border-subtle p-4">
      <div className="flex flex-wrap items-center gap-x-3 gap-y-2">
        <Button
          type="button"
          variant="outline"
          disabled={check.isPending}
          onClick={() => check.mutate({ path: { agent_uid: agentUID, binding_name: bindingName } })}>
          {t('console.signal_check.action')}
        </Button>
        <p className="text-xs text-fg-secondary">{t('console.signal_check.saved_settings')}</p>
      </div>
      <p
        role="status"
        className={cn(
          'text-sm',
          check.isError && 'text-fg-destructive',
          check.isPending && 'text-fg-secondary',
          (check.isIdle || check.isSuccess) && 'sr-only'
        )}>
        {check.isPending && t('console.signal_check.running')}
        {check.error && requestErrorMessage(check.error)}
        {check.isSuccess && t('console.signal_check.finished')}
      </p>
      {report ? (
        <dl className="grid gap-3 text-sm">
          <div>
            <dt className="font-medium">{t('console.signal_check.bot')}</dt>
            <dd className="text-fg-secondary">
              {t(`console.signal_check.bot_${report.bot_status}`)}
              {report.bot_name || report.bot_open_id ? (
                <p className="wrap-anywhere">{[report.bot_name, report.bot_open_id].filter(Boolean).join(' · ')}</p>
              ) : null}
            </dd>
          </div>
          <div>
            <dt className="font-medium">{t('console.signal_check.connection')}</dt>
            <dd className="text-fg-secondary">{t(`console.signal_check.connection_${report.connection_status}`)}</dd>
          </div>
          <div>
            <dt className="font-medium">{t('console.signal_check.permissions')}</dt>
            <dd className="text-fg-secondary">
              {missingScopes == null
                ? t('console.signal_check.scopes_unavailable')
                : hasMissingScopes
                  ? t('console.signal_check.scopes_missing')
                  : t('console.signal_check.scopes_granted')}
              {hasMissingScopes ? (
                <ul className="list-disc space-y-1 ps-5 pt-1">
                  {missingScopes?.map(scope => (
                    <li key={scope}>
                      <code className="wrap-anywhere">{scope}</code>
                    </li>
                  ))}
                </ul>
              ) : null}
            </dd>
          </div>
        </dl>
      ) : null}
      {report?.bot_status === 'active' && report.connection_status === 'connected' && !hasMissingScopes ? (
        <p className="text-sm text-fg-secondary">{t('console.signal_check.try_mention')}</p>
      ) : null}
    </div>
  )
}
