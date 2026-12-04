# Feature Technical Implementation: [Feature/Domain Name]

## 1. Data Model & Database Schema Changes
*Define database tables, columns, constraints, and relationships. All code, database objects, and keys must be in English.*

- **Model Name**: `[ModelName]`
  - `[attribute_name]`: [type] (e.g. `name: string` - note that database content data itself is stored in Spanish)
- **Associations**:
  - `belongs_to :[association]`
  - `has_many :[association]`
- **Validations & Constraints**:
  - `validates :name, presence: true`

## 2. Controllers & Routing
*Define Rails routing endpoints and controller structures. All names and parameters must be in English.*

- **Routes**:
  - `resources :[resources_name], only: [:index, :new, :create]`
- **Controller**: `[Name]Controller`
  - Action methods and parameter requirements. Use `params.expect` (Rails 8+ syntax).

## 3. UI, Views & Locale i18n
*Define user-facing interfaces, translations, and templates. All UI text, alerts, buttons, and validation messages must be in Spanish via locales.*

- **Views**: `app/views/[directory]/` templates using ERB and standard Biteclub style.
- **Locale File**: Add keys to `config/locales/es.yml`:
  ```yaml
  es:
    [controller_name]:
      [action_name]:
        success: "¡[Action] exitosa!"
        failure: "Error al [action]."
  ```

## 4. Acceptance Criteria
*Gherkin-style scenarios describing behavior to be covered in model/request specs.*
- **Scenario**: [Scenario Name]
  - **Given** [preconditions]
  - **When** [actions]
  - **Then** [expected outcomes]

## 5. PR Stack Plan (Required if Total Feature > ~400 LOC)
*Break medium/large features into small, independently green stacked PRs (~200–400 LOC each, max ~500 LOC; no limit on PR count) so each PR can be reviewed manually in <5 minutes.*

| PR | Branch | Base | Scope / Files | Est. LOC |
| :--- | :--- | :--- | :--- | :---: |
| `1/N` | `feat/feat-XX-p1-schema-models` | `main` | `overview.md`, migrations, models + model specs | ~250 |
| `2/N` | `feat/feat-XX-p2-<service>` | `feat/feat-XX-p1-schema-models` | Service logic + unit specs | ~300 |
| `...` | `feat/feat-XX-p<k>-<slice>` | `feat/feat-XX-p<k-1>-...` | Controllers, UI surfaces, PWA, etc. (1 cohesive slice per PR) | ~300 |
| `N/N` | `feat/feat-XX-pN-close` | `feat/feat-XX-p<N-1>-...` | Visual QA fixes (if any) + `History.md` + cleanup (`close-feature`) | ~100 |
